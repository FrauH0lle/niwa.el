package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	errGitLabLimit      = pollStatus("GitLab repository scan exceeded its request or response byte limit")
	errGitLabResponse   = pollStatus("invalid GitLab response")
	errGitLabPagination = pollStatus("invalid GitLab pagination headers")
	errGitLabPaced      = pollStatus("GitLab rate limit: polling paused")
	errGitLabAccess     = pollStatus("GitLab refused access to an API endpoint")
	errGitLabRejected   = pollStatus("credential rejected")
	errGitLabScopes     = pollStatus("GitLab credential scopes not verified")
	errGitLabBroad      = pollStatus("GitLab credential must have read_api and at most read_repository")
	errGitLabVersion    = pollStatus("version not verified")
	errGitLabOld        = pollStatus("version too old")
	stopGitLabPages     = pollStatus("GitLab scan reached its cutoff")
)

type gitlabSource struct {
	pollPacer
	config       sourceConfig
	api, host    string
	apiPath      string
	token        string
	scrubSlot    int
	credentialAt time.Time
	prepared     bool
	readyErr     error
	status       sourceStatus
	requestsLeft int
	bytesLeft    int
}

func newGitLab(cfg sourceConfig, token string, scrubSlot int, now func() time.Time) *gitlabSource {
	u, _ := url.Parse(cfg.BaseURL)
	return &gitlabSource{
		config: cfg, api: cfg.BaseURL + "/api/v4", host: u.Host, apiPath: u.Path + "/api/v4/",
		token: token, scrubSlot: scrubSlot, pollPacer: pollPacer{now: now},
		status: sourceStatus{sourceIdentity: cfg.sourceIdentity, VersionStatus: errGitLabVersion.Error()},
	}
}

func (s *gitlabSource) Name() string                { return s.config.Name }
func (*gitlabSource) ValidRepository(r string) bool { return validGitLabProject(r) }
func (s *gitlabSource) pollStatus() sourceStatus    { return s.status }

func (s *gitlabSource) credentialStatus(status string) {
	s.status.Credential = &pollCredentialStatus{Status: status, ExpiresAt: "unknown"}
}

func (s *gitlabSource) refreshCredential(g *gateway, path string) {
	s.prepared, s.readyErr = false, nil
	token, err := pollingToken(g.configuredInbox, g.inbox, path)
	if err != nil {
		s.credentialAt = time.Time{}
		s.prepared, s.readyErr = true, pollStatus("cannot read GitLab polling credential")
		s.credentialStatus(s.readyErr.Error())
		return
	}
	if g.broker != nil && g.broker.holdsCredential(token) {
		s.credentialAt = time.Time{}
		s.prepared, s.readyErr = true, pollStatus("polling and broker credentials must be distinct")
		s.credentialStatus(s.readyErr.Error())
		return
	}
	if token != s.token {
		s.token, s.credentialAt = token, time.Time{}
		g.credentials[s.scrubSlot] = jsonStringContents(token)
		s.credentialStatus(errGitLabScopes.Error())
	}
}

func (s *gitlabSource) prepare(ctx context.Context) error {
	if !s.prepared {
		s.prepared, s.readyErr = true, s.verifyCredential(ctx)
		if s.readyErr == nil {
			s.readyErr = s.verifyVersion(ctx)
		}
	}
	return s.readyErr
}

func (s *gitlabSource) verifyCredential(ctx context.Context) error {
	if !s.credentialAt.IsZero() && s.now().Before(s.credentialAt.Add(24*time.Hour)) {
		if expiry := s.status.Credential.ExpiresAt; expiry == "unknown" || s.now().UTC().Format(time.DateOnly) < expiry {
			return nil
		}
	}
	s.credentialAt = time.Time{}
	s.credentialStatus(errGitLabScopes.Error())
	var token struct {
		ID        int64
		Scopes    []string
		Active    *bool
		Revoked   bool
		ExpiresAt string `json:"expires_at"`
	}
	if _, err := s.get(ctx, "/personal_access_tokens/self", nil, &token); err != nil {
		if err == errGitLabRejected || err == errGitLabPaced {
			return err
		}
		return errGitLabScopes
	}
	if token.Revoked || token.Active != nil && !*token.Active {
		s.credentialStatus(errGitLabRejected.Error())
		return errGitLabRejected
	}
	if token.Scopes == nil {
		return errGitLabScopes
	}
	if !slices.Contains(token.Scopes, "read_api") || slices.ContainsFunc(token.Scopes, func(scope string) bool {
		return scope != "read_api" && scope != "read_repository"
	}) {
		s.credentialStatus(errGitLabBroad.Error())
		return errGitLabBroad
	}
	s.credentialStatus("verified")
	s.status.Credential.ID = max(0, token.ID)
	if expiry, err := time.Parse(time.DateOnly, token.ExpiresAt); err == nil {
		if !s.now().Before(expiry) {
			s.credentialStatus(errGitLabRejected.Error())
			return errGitLabRejected
		}
		s.status.Credential.ExpiresAt = expiry.Format(time.DateOnly)
	}
	s.credentialAt = s.now()
	return nil
}

var gitLabVersion = regexp.MustCompile(`^([0-9]+)\.([0-9]+)\.[0-9]+(?:[-+][A-Za-z0-9.+-]+)?$`)

func (s *gitlabSource) verifyVersion(ctx context.Context) error {
	if s.status.VersionStatus == "verified" {
		return nil
	}
	var info struct{ Version string }
	if _, err := s.get(ctx, "/version", nil, &info); err != nil {
		if err == errGitLabRejected || err == errGitLabPaced {
			return err
		}
		return errGitLabVersion
	}
	parts := gitLabVersion.FindStringSubmatch(info.Version)
	if parts == nil {
		return errGitLabVersion
	}
	major, e1 := strconv.Atoi(parts[1])
	minor, e2 := strconv.Atoi(parts[2])
	if e1 != nil || e2 != nil || len(info.Version) > 80 {
		return errGitLabVersion
	}
	s.status.Version = info.Version
	if major < 18 || major == 18 && minor < 11 {
		s.status.VersionStatus = errGitLabOld.Error()
		return errGitLabOld
	}
	s.status.VersionStatus = "verified"
	return nil
}

func (s *gitlabSource) get(ctx context.Context, endpoint string, query url.Values, out any) (http.Header, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// An instance's pause must not hold up the other serially polled sources.
	if s.now().Before(s.notBefore) {
		return nil, errGitLabPaced
	}
	if s.requestsLeft == 0 || s.bytesLeft == 0 {
		return nil, errGitLabLimit
	}
	s.requestsLeft--
	target := s.api + endpoint
	if len(query) != 0 {
		target += "?" + query.Encode()
	}
	req, err := newPollGET(ctx, target, s.host, s.apiPath)
	if err != nil {
		return nil, errGitLabResponse
	}
	req.Header.Set("PRIVATE-TOKEN", s.token)
	req.Header.Set("Accept", "application/json")
	resp, err := s.config.client.Do(req)
	if err != nil {
		return nil, pollStatus("GitLab request failed")
	}
	defer resp.Body.Close()
	h := resp.Header
	retry, remaining, reset := h.Get("Retry-After"), h.Get("RateLimit-Remaining"), h.Get("RateLimit-Reset")
	_, retryDateErr := http.ParseTime(retry)
	throttled := resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusForbidden &&
		(remaining == "0" || retryDateErr == nil || secondsHeader(retry) > 0 || retry == "0")
	if throttled && remaining == "" {
		remaining = "0"
	}
	s.observe(retry, remaining, reset, 0, throttled)
	if throttled {
		return nil, errGitLabPaced
	}
	switch resp.StatusCode {
	case http.StatusUnauthorized:
		s.credentialAt, s.readyErr = time.Time{}, errGitLabRejected
		s.credentialStatus(errGitLabRejected.Error())
		return nil, errGitLabRejected
	case http.StatusForbidden:
		return nil, errGitLabAccess
	case http.StatusNotFound:
		return nil, errPollNotFound
	case http.StatusOK:
	default:
		return nil, pollStatus("GitLab returned an unexpected status")
	}
	const limit = 32 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, int64(min(limit, s.bytesLeft))+1))
	if len(data) > s.bytesLeft {
		return nil, errGitLabLimit
	}
	s.bytesLeft -= len(data)
	if err != nil || len(data) > limit || json.Unmarshal(data, out) != nil {
		return nil, errGitLabResponse
	}
	return h, nil
}

func gitLabPages[T any](ctx context.Context, s *gitlabSource, endpoint string, query url.Values, visit func([]T, http.Header) error) error {
	return gitLabPagesFrom(ctx, s, endpoint, query, 1, func(items []T, h http.Header, _ int) error {
		return visit(items, h)
	})
}

func gitLabPagesFrom[T any](ctx context.Context, s *gitlabSource, endpoint string, query url.Values, start int, visit func([]T, http.Header, int) error) error {
	query.Set("per_page", "100")
	for page := start; ; page++ {
		if page > 1 {
			query.Set("page", strconv.Itoa(page))
		}
		var items []T
		h, err := s.get(ctx, endpoint, query, &items)
		if err != nil {
			if page > 1 && err == errPollNotFound {
				return errGitLabPagination
			}
			return err
		}
		if items == nil {
			return errGitLabResponse
		}
		if err := visit(items, h, page); err == stopGitLabPages {
			return nil
		} else if err != nil {
			return err
		}
		next, err := s.nextPage(endpoint, h, page)
		if err != nil || !next {
			return err
		}
	}
}

// Reuse only the page number, never a server-provided URL or filters.
func (s *gitlabSource) nextPage(endpoint string, h http.Header, page int) (bool, error) {
	want := strconv.Itoa(page + 1)
	nextHeader := h.Get("X-Next-Page")
	if nextHeader != "" && nextHeader != want {
		return false, errGitLabPagination
	}
	base, _ := url.Parse(s.api + endpoint)
	var found bool
	for _, link := range strings.Split(strings.Join(h.Values("Link"), ","), ",") {
		if strings.TrimSpace(link) == "" {
			continue
		}
		target, params, ok := strings.Cut(strings.TrimSpace(link), ">")
		if !ok || !strings.HasPrefix(target, "<") {
			return false, errGitLabPagination
		}
		for _, param := range strings.Split(params, ";") {
			name, value, _ := strings.Cut(param, "=")
			if strings.TrimSpace(name) != "rel" || !slices.Contains(strings.Fields(strings.Trim(strings.TrimSpace(value), `"`)), "next") {
				continue
			}
			u, err := base.Parse(target[1:])
			if err != nil || found || u.Scheme != base.Scheme || u.Host != base.Host || u.User != nil || u.Fragment != "" || u.Path != base.Path {
				return false, errGitLabPagination
			}
			q, err := url.ParseQuery(u.RawQuery)
			if err != nil || len(q["page"]) != 1 || q.Get("page") != want {
				return false, errGitLabPagination
			}
			found = true
		}
	}
	return found || nextHeader != "", nil
}
