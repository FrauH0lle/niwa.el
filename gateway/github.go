package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

const githubAPI = "https://api.github.com"
const dependabotID = 49699333

const (
	githubMaxPollRequests = 1000
	githubMaxPollBytes    = 128 << 20
)

// The gateway polls repositories serially, sharing one cache and request deadline.
type githubSource struct {
	http          *http.Client
	token         string
	cache         map[string]githubPage
	cacheBytes    int
	now           func() time.Time
	notBefore     time.Time
	backoff       time.Duration
	rateRemaining *int
	requestsLeft  int
	bytesLeft     int
}

type githubPage struct {
	etag, links string
	body        []byte
}

func (p githubPage) size(endpoint string) int {
	return len(endpoint) + len(p.etag) + len(p.links) + len(p.body)
}

func newGitHub(token string, now func() time.Time) *githubSource {
	return &githubSource{
		token: token, cache: make(map[string]githubPage), now: now,
		http: &http.Client{Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}},
	}
}

var errGitHubNotFound = errors.New("GitHub object unavailable")
var errGitHubUnprocessable = errors.New("GitHub could not process request")
var errGitHubPollLimit = errors.New("GitHub repository scan exceeded its request or response byte limit")
var errGitHubCheckpoint = errors.New("invalid GitHub checkpoint")
var errGitHubPagination = errors.New("invalid GitHub pagination link")

func secondsHeader(value string) time.Duration {
	n, err := strconv.ParseUint(value, 10, 32)
	if err != nil {
		return 0
	}
	return time.Duration(n) * time.Second
}

func (s *githubSource) pace(resp *http.Response) {
	now := s.now()
	h := resp.Header
	retry := secondsHeader(h.Get("Retry-After"))
	if date, err := http.ParseTime(h.Get("Retry-After")); err == nil {
		retry = max(0, date.Sub(now))
	}
	if remaining, err := strconv.Atoi(h.Get("X-RateLimit-Remaining")); err == nil && remaining >= 0 {
		s.rateRemaining = &remaining
		if remaining == 0 {
			if epoch, err := strconv.ParseInt(h.Get("X-RateLimit-Reset"), 10, 64); err == nil {
				retry = max(retry, time.Unix(epoch, 0).Sub(now))
			}
			if retry <= 0 {
				retry = time.Minute
			}
		}
	}
	if resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusTooManyRequests {
		s.backoff = min(15*time.Minute, max(time.Minute, 2*s.backoff))
		if retry == 0 {
			retry = s.backoff
		}
	} else {
		s.backoff = 0
	}
	s.notBefore = now.Add(max(retry, secondsHeader(h.Get("X-Poll-Interval"))))
}

func (s *githubSource) get(ctx context.Context, endpoint string, out any) (string, error) {
	if s.requestsLeft == 0 || s.bytesLeft == 0 {
		return "", errGitHubPollLimit
	}
	s.requestsLeft--
	if delay := s.notBefore.Sub(s.now()); delay > 0 {
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, githubAPI+endpoint, nil)
	if err != nil || req.URL.Scheme != "https" || req.URL.Host != "api.github.com" || !strings.HasPrefix(req.URL.Path, "/repos/") {
		return "", errors.New("invalid GitHub request")
	}
	req.Header.Set("Authorization", "Bearer "+s.token)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	req.Header.Set("User-Agent", "niwa-gateway")
	cached, found := s.cache[endpoint]
	if found {
		req.Header.Set("If-None-Match", cached.etag)
	}
	resp, err := s.http.Do(req)
	if err != nil {
		return "", errors.New("GitHub request failed")
	}
	defer resp.Body.Close()
	s.pace(resp)
	switch resp.StatusCode {
	case http.StatusNotFound:
		return "", errGitHubNotFound
	case http.StatusUnprocessableEntity:
		return "", errGitHubUnprocessable
	case http.StatusNotModified:
		if len(cached.body) > s.bytesLeft {
			return "", errGitHubPollLimit
		}
		s.bytesLeft -= len(cached.body)
		if !found || json.Unmarshal(cached.body, out) != nil {
			return "", errors.New("GitHub returned 304 without a usable cached response")
		}
		return cached.links, nil
	case http.StatusOK:
	default:
		return "", errors.New("GitHub returned an unexpected status")
	}
	const limit = 32 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, int64(min(limit, s.bytesLeft))+1))
	if len(data) > s.bytesLeft {
		return "", errGitHubPollLimit
	}
	s.bytesLeft -= len(data)
	if err != nil || len(data) > limit || json.Unmarshal(data, out) != nil {
		return "", errors.New("invalid GitHub response")
	}
	page := githubPage{resp.Header.Get("ETag"), strings.Join(resp.Header.Values("Link"), ","), data}
	if found {
		s.cacheBytes -= cached.size(endpoint)
		delete(s.cache, endpoint)
	}
	const cacheLimit = 64 << 20
	if size := page.size(endpoint); page.etag != "" && size <= cacheLimit {
		if s.cacheBytes+size > cacheLimit {
			clear(s.cache)
			s.cacheBytes = 0
		}
		s.cache[endpoint] = page
		s.cacheBytes += size
	}
	return page.links, nil
}

// GitHub may link by numeric repository ID; reuse only the page, not its URL.
// shortcut: numbered Link pages only, extend when a source requires cursor links.
func nextGitHubPage(endpoint, links string, current int) (int, error) {
	if links == "" {
		return 0, nil
	}
	invalid := errGitHubPagination
	base, _ := url.Parse(githubAPI + endpoint)
	var next int
	for _, link := range strings.Split(links, ",") {
		target, params, ok := strings.Cut(strings.TrimSpace(link), ">")
		if !ok || !strings.HasPrefix(target, "<") {
			return 0, invalid
		}
		for _, param := range strings.Split(params, ";") {
			name, value, _ := strings.Cut(param, "=")
			if strings.TrimSpace(name) != "rel" || !slices.Contains(strings.Fields(strings.Trim(strings.TrimSpace(value), `"`)), "next") {
				continue
			}
			u, err := base.Parse(target[1:])
			if err != nil || u.Scheme != base.Scheme || u.Host != base.Host || u.User != nil || u.Fragment != "" || next != 0 {
				return 0, invalid
			}
			if !strings.EqualFold(u.Path, base.Path) {
				parts := strings.SplitN(u.Path, "/", 4)
				original := strings.SplitN(base.Path, "/", 5)
				if len(parts) != 4 || len(original) != 5 || parts[1] != "repositories" || parts[3] != original[4] {
					return 0, invalid
				}
				if id, err := strconv.ParseUint(parts[2], 10, 64); err != nil || id == 0 {
					return 0, invalid
				}
			}
			query, err := url.ParseQuery(u.RawQuery)
			if err != nil || len(query["page"]) != 1 {
				return 0, invalid
			}
			if next, err = strconv.Atoi(query.Get("page")); err != nil || next != current+1 {
				return 0, invalid
			}
		}
	}
	return next, nil
}

func githubList[T any](ctx context.Context, s *githubSource, endpoint string, query url.Values, envelope ...string) ([]T, error) {
	var items []T
	err := githubPages(ctx, s, endpoint, query, func(part []T) error {
		items = append(items, part...)
		return nil
	}, envelope...)
	if err != nil {
		return nil, err
	}
	return items, nil
}

func githubPages[T any](ctx context.Context, s *githubSource, endpoint string, query url.Values, visit func([]T) error, envelope ...string) error {
	for page := 1; page != 0; {
		var part []T
		var fields map[string]json.RawMessage
		var out any = &part
		if len(envelope) > 0 {
			out = &fields
		}
		links, err := s.get(ctx, endpoint+"?"+query.Encode(), out)
		if err != nil {
			if page != 1 && errors.Is(err, errGitHubNotFound) {
				return errors.New("incomplete GitHub list")
			}
			return err
		}
		if len(envelope) > 0 && json.Unmarshal(fields[envelope[0]], &part) != nil {
			return errors.New("invalid GitHub list envelope")
		}
		if part == nil {
			return errors.New("incomplete GitHub list")
		}
		if err := visit(part); err != nil {
			return err
		}
		page, err = nextGitHubPage(endpoint, links, page)
		if err != nil {
			return err
		}
		query.Set("page", strconv.Itoa(page))
	}
	return nil
}

type githubPull struct {
	Number             int64
	Title, Body, State string
	Merged             bool
	MergedAt           *time.Time `json:"merged_at"`
	User               *struct {
		ID          int64
		Login, Type string
	}
	Association string `json:"author_association"`
	Head        struct{ SHA string }
	Base        struct{ Ref string }
}

func (pr githubPull) observation(repo, kind string) Observation {
	number := strconv.FormatInt(pr.Number, 10)
	path := repo + "/pull/" + number
	var author *Author
	if pr.User != nil {
		author = &Author{ID: pr.User.ID, Login: pr.User.Login, Type: pr.User.Type, Association: pr.Association}
	}
	return Observation{
		ObjectKind: "pull", ObjectID: number, Thread: "github:" + path,
		Kinds: []string{kind}, URL: "https://github.com/" + path, Author: author,
		Snapshot: Snapshot{Title: pr.Title, Body: pr.Body, State: pr.State, HeadSHA: pr.Head.SHA, BaseRef: pr.Base.Ref},
	}
}

type githubCheckpoint struct {
	OpenPulls       []int64                `json:"open_pulls,omitempty"`
	PullCI          map[int64]githubPullCI `json:"pull_ci,omitempty"`
	CommentsThrough *time.Time             `json:"comments_through,omitempty"`
}

func readGitHubCheckpoint(checkpoint string) (githubCheckpoint, map[int64]bool, error) {
	var prior githubCheckpoint
	if checkpoint != "" {
		data := []byte(checkpoint)
		var fields map[string]json.RawMessage
		if json.Unmarshal(data, &fields) != nil || fields == nil || json.Unmarshal(data, &prior) != nil {
			return prior, nil, errGitHubCheckpoint
		}
		for key, value := range fields {
			if (key != "open_pulls" && key != "pull_ci" && key != "comments_through") || bytes.Equal(value, []byte("null")) {
				return prior, nil, errGitHubCheckpoint
			}
		}
	}
	previous := make(map[int64]bool, len(prior.OpenPulls))
	for _, number := range prior.OpenPulls {
		if number <= 0 || previous[number] {
			return prior, nil, errGitHubCheckpoint
		}
		previous[number] = true
	}
	for number, ci := range prior.PullCI {
		if !previous[number] || !validDigest(ci.PRHash) ||
			!(ci.Base.SHA == "unknown" || validGitHubSHA(ci.Base.SHA)) || !ci.Head.validFinals() || !ci.Base.validFinals() {
			return prior, nil, errGitHubCheckpoint
		}
	}
	if prior.CommentsThrough != nil && prior.CommentsThrough.IsZero() {
		return prior, nil, errGitHubCheckpoint
	}
	return prior, previous, nil
}

func (s *githubSource) Poll(ctx context.Context, repo, checkpoint string) (batch Batch, err error) {
	defer func() { batch.RateRemaining = s.rateRemaining }()
	prior, previous, err := readGitHubCheckpoint(checkpoint)
	if err != nil {
		return Batch{}, err
	}
	s.requestsLeft, s.bytesLeft = githubMaxPollRequests, githubMaxPollBytes
	next := githubCheckpoint{PullCI: make(map[int64]githubPullCI)}
	endpoint := "/repos/" + repo + "/pulls"
	seen := make(map[int64]bool)
	var pulls []githubPull
	err = githubPages(ctx, s, endpoint, url.Values{"per_page": {"100"}, "state": {"open"}}, func(page []githubPull) error {
		for _, pr := range page {
			if pr.Number <= 0 || pr.State != "open" || seen[pr.Number] {
				return errors.New("invalid open pull list")
			}
			seen[pr.Number] = true
			if pr.User != nil && pr.User.ID == dependabotID {
				pulls = append(pulls, pr)
			} else if previous[pr.Number] {
				next.keepPull(pr.Number, prior)
			}
		}
		return nil
	})
	if err != nil {
		return Batch{}, err
	}
	for _, pr := range pulls {
		kind := "pr_opened"
		if previous[pr.Number] {
			kind = "pr_updated"
		}
		ob := pr.observation(repo, kind)
		facts, err := s.pullFacts(ctx, "/repos/"+repo, &ob, prior.PullCI[pr.Number])
		if err != nil {
			return Batch{}, err
		}
		next.OpenPulls = append(next.OpenPulls, pr.Number)
		next.PullCI[pr.Number] = facts
		batch.Observations = append(batch.Observations, ob)
	}
	for _, number := range prior.OpenPulls {
		if seen[number] {
			continue
		}
		var pr githubPull
		_, err := s.get(ctx, endpoint+"/"+strconv.FormatInt(number, 10), &pr)
		if err != nil && !errors.Is(err, errGitHubNotFound) {
			return Batch{}, err
		}
		if err == nil && (pr.Number != number || (pr.User != nil && pr.User.ID != dependabotID)) {
			return Batch{}, errors.New("invalid missing pull detail")
		}
		if err == nil && (pr.State == "closed" || pr.Merged || pr.MergedAt != nil) {
			pr.State = "closed"
			ob := pr.observation(repo, "pr_closed")
			if _, err := s.pullFacts(ctx, "/repos/"+repo, &ob, prior.PullCI[number]); err != nil {
				return Batch{}, err
			}
			batch.Observations = append(batch.Observations, ob)
		} else {
			// An inaccessible or still-open pull is not evidence of closure.
			next.keepPull(number, prior)
		}
	}
	slices.Sort(next.OpenPulls)
	comments, through, err := s.pollComments(ctx, repo, prior.CommentsThrough)
	if err != nil {
		return Batch{}, err
	}
	batch.Observations = append(batch.Observations, comments...)
	next.CommentsThrough = through
	data, _ := json.Marshal(next)
	batch.Checkpoint = string(data)
	return batch, nil
}

func (c *githubCheckpoint) keepPull(number int64, prior githubCheckpoint) {
	c.OpenPulls = append(c.OpenPulls, number)
	if ci, ok := prior.PullCI[number]; ok {
		c.PullCI[number] = ci
	}
}
