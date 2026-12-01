package main

import (
	"context"
	"errors"
	"net/url"
	"slices"
	"strconv"
	"strings"
)

type githubPullCI struct {
	PRHash string         `json:"pr_hash"`
	Head   githubCommitCI `json:"head"`
	Base   githubCommitCI `json:"base"`
}

type githubCommitCI struct {
	SHA    string                 `json:"sha"`
	Branch string                 `json:"branch,omitempty"`
	Finals map[string]githubFinal `json:"finals,omitempty"`
}

type githubFinal struct {
	ID         int64  `json:"id"`
	Attempt    int    `json:"attempt"`
	Conclusion string `json:"conclusion"`
}

// First match wins across workflows, so a failed workflow isn't hidden by a success.
var githubConclusions = []string{
	"failure", "timed_out", "startup_failure", "action_required", "stale",
	"cancelled", "success", "neutral", "skipped",
}

func githubFailed(conclusion string) bool {
	switch conclusion {
	case "failure", "timed_out", "startup_failure", "action_required", "stale":
		return true
	}
	return false
}

func (c githubCommitCI) conclusion() string {
	for _, conclusion := range githubConclusions {
		for _, final := range c.Finals {
			if final.Conclusion == conclusion {
				return conclusion
			}
		}
	}
	return "unknown"
}

func (c githubCommitCI) validFinals() bool {
	for key, final := range c.Finals {
		id, event, ok := strings.Cut(key, ":")
		workflow, err := strconv.ParseInt(id, 10, 64)
		if !ok || err != nil || workflow <= 0 || len(event) > 64 || !validGitHubSHA(c.SHA) ||
			final.ID <= 0 || final.Attempt < 0 || !slices.Contains(githubConclusions, final.Conclusion) {
			return false
		}
	}
	return true
}

func (s *githubSource) pullFacts(ctx context.Context, endpoint string, ob *Observation, prior githubPullCI) (githubPullCI, error) {
	if err := s.baseFacts(ctx, endpoint, ob); err != nil {
		return githubPullCI{}, err
	}
	snapshot := &ob.Snapshot
	head, pending, err := s.commitCI(ctx, endpoint, snapshot.HeadSHA, "", prior.Head)
	if err != nil {
		return githubPullCI{}, err
	}
	base, _, err := s.commitCI(ctx, endpoint, snapshot.MergeBase, snapshot.BaseRef, prior.Base)
	if err != nil {
		return githubPullCI{}, err
	}
	snapshot.MergeBaseCI = base.conclusion()
	prHash := snapshot.changeHash()
	snapshot.CIConclusion = head.conclusion()
	ob.Context.PendingChecks = pending
	if githubFailed(snapshot.CIConclusion) {
		snapshot.FailingJobs, err = s.failingJobs(ctx, endpoint, head)
		if err != nil {
			return githubPullCI{}, err
		}
	}
	var failed, recovered bool
	if head.SHA != prior.Head.SHA {
		prior.Head.Finals = nil
	}
	if len(head.Finals) > 0 {
		snapshot.finalChecks = make(map[string]string, len(head.Finals))
	}
	for key, final := range head.Finals {
		snapshot.finalChecks[key] = final.Conclusion
		previous := prior.Head.Finals[key].Conclusion
		failed = failed || (githubFailed(final.Conclusion) && previous != final.Conclusion)
		recovered = recovered || (final.Conclusion == "success" && githubFailed(previous))
	}
	if failed && ob.Kinds[0] != "pr_closed" {
		if ob.Kinds[0] == "pr_updated" && prHash == prior.PRHash && !recovered {
			ob.Kinds = nil
		}
		ob.Kinds = append(ob.Kinds, "check_failed")
	}
	return githubPullCI{PRHash: prHash, Head: head, Base: base}, nil
}

func (s *githubSource) commitCI(ctx context.Context, endpoint, sha, branch string, prior githubCommitCI) (githubCommitCI, []string, error) {
	next := githubCommitCI{SHA: sha, Branch: branch}
	if !validGitHubSHA(sha) {
		return next, nil, nil
	}
	type run struct {
		githubFinal
		WorkflowID int64 `json:"workflow_id"`
		Number     int   `json:"run_number"`
		Attempt    int   `json:"run_attempt"`
		Event      string
		Status     string
	}
	query := url.Values{"per_page": {"100"}, "head_sha": {sha}}
	if branch != "" {
		query.Set("branch", branch)
	}
	runs, err := githubList[run](ctx, s, endpoint+"/actions/runs", query, "workflow_runs")
	if errors.Is(err, errGitHubNotFound) {
		return next, nil, nil
	}
	if err != nil {
		return next, nil, err
	}
	newer := func(r, old run) bool {
		return r.Number > old.Number || (r.Number == old.Number &&
			(r.ID > old.ID || (r.ID == old.ID && r.Attempt > old.Attempt)))
	}
	latest := make(map[string]run)
	completed := make(map[string]run)
	for _, r := range runs {
		if r.ID <= 0 || r.WorkflowID <= 0 || r.Number < 0 || r.Attempt < 0 || len(r.Event) > 64 {
			return next, nil, errors.New("invalid GitHub workflow run")
		}
		key := strconv.FormatInt(r.WorkflowID, 10) + ":" + r.Event
		if newer(r, latest[key]) {
			latest[key] = r
		}
		if r.Status == "completed" && slices.Contains(githubConclusions, r.Conclusion) && newer(r, completed[key]) {
			completed[key] = r
		}
	}
	if sha != prior.SHA || branch != prior.Branch {
		prior.Finals = nil
	}
	next.Finals = make(map[string]githubFinal, len(completed))
	for key, r := range completed {
		r.githubFinal.Attempt = r.Attempt
		next.Finals[key] = r.githubFinal
	}
	var pending []string
	for key, r := range latest {
		switch r.Status {
		case "queued", "in_progress", "requested", "waiting", "pending":
			pending = append(pending, r.Status)
			// A rerun can replace its completed attempt in the API response.
			final, fresh := prior.Finals[key], next.Finals[key]
			if final.ID > fresh.ID || (final.ID == fresh.ID && final.Attempt > fresh.Attempt) {
				next.Finals[key] = final
			}
		}
	}
	slices.Sort(pending)
	return next, slices.Compact(pending), nil
}

func (s *githubSource) failingJobs(ctx context.Context, endpoint string, ci githubCommitCI) ([]string, error) {
	type job struct{ Name, Conclusion string }
	var names []string
	for _, final := range ci.Finals {
		if !githubFailed(final.Conclusion) {
			continue
		}
		path := endpoint + "/actions/runs/" + strconv.FormatInt(final.ID, 10)
		if final.Attempt > 0 {
			path += "/attempts/" + strconv.Itoa(final.Attempt)
		}
		jobs, err := githubList[job](ctx, s, path+"/jobs", url.Values{"per_page": {"100"}}, "jobs")
		if errors.Is(err, errGitHubNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, j := range jobs {
			if j.Name != "" && githubFailed(j.Conclusion) {
				names = append(names, j.Name)
			}
		}
	}
	slices.Sort(names)
	return slices.Compact(names), nil
}

func validGitHubSHA(sha string) bool {
	return sha != "" && len(sha) <= 40 && strings.Trim(sha, "0123456789abcdefABCDEF") == ""
}

func (s *githubSource) baseFacts(ctx context.Context, endpoint string, ob *Observation) error {
	snapshot := &ob.Snapshot
	snapshot.MergeBase = "unknown"
	if snapshot.BaseRef == "" || !validGitHubSHA(snapshot.HeadSHA) {
		return nil
	}
	if strings.Contains(snapshot.BaseRef, "..") || strings.Contains("/"+snapshot.BaseRef+"/", "/./") || strings.ContainsAny(snapshot.BaseRef, `:\`) {
		return nil
	}
	var cmp struct {
		BehindBy  *int                 `json:"behind_by"`
		MergeBase struct{ SHA string } `json:"merge_base_commit"`
	}
	_, err := s.get(ctx, endpoint+"/compare/"+url.PathEscape(snapshot.BaseRef)+"..."+snapshot.HeadSHA+"?per_page=1", &cmp)
	if errors.Is(err, errGitHubNotFound) || errors.Is(err, errGitHubUnprocessable) {
		return nil
	}
	if err != nil {
		return err
	}
	if cmp.BehindBy != nil && *cmp.BehindBy >= 0 {
		behind := *cmp.BehindBy > 0
		snapshot.Behind, ob.Context.BehindBy = &behind, cmp.BehindBy
	}
	if validGitHubSHA(cmp.MergeBase.SHA) {
		snapshot.MergeBase = cmp.MergeBase.SHA
	}
	return nil
}
