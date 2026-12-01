package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
)

const forgeOpen = "pr_open"

func validForgeBase(base string) bool {
	return base != "" && len(base) <= 255 && !strings.ContainsFunc(base, func(c rune) bool { return c <= ' ' || c == 127 })
}

func forkOwner(fork string) string { owner, _, _ := strings.Cut(fork, "/"); return owner }

// branchPR returns the agent's only PR from its fork branch into repo, nil for none, and ok=false when unverifiable.
func (f *forgeBroker) branchPR(ctx context.Context, repo, branch string) (pr *forgePR, ok bool) {
	p := f.broker.config.Forge.Repositories[repo]
	query := url.Values{"state": {"all"}, "per_page": {"100"}, "head": {forkOwner(p.Fork) + ":" + branch}}
	r, err := f.github(ctx, f.pat, http.MethodGet, "/repos/"+repo+"/pulls?"+query.Encode(), nil)
	if err != nil {
		return nil, false
	}
	defer r.Body.Close()
	var prs []forgePR
	if r.StatusCode != 200 || r.Header.Get("Link") != "" || readBoundedJSON(r.Body, 1<<20, &prs) != nil || prs == nil || len(prs) > 1 {
		return nil, false
	}
	if len(prs) == 0 {
		return nil, true
	}
	pr = &prs[0]
	if pr.Number <= 0 || pr.Head.Ref != branch || !strings.EqualFold(pr.Head.Repo.Name, p.Fork) || !strings.EqualFold(pr.Base.Repo.Name, repo) {
		return nil, false
	}
	return pr, true
}

func (f *forgeBroker) observeOpen(ctx context.Context, o forgeOperation) string {
	pr, ok := f.branchPR(ctx, o.Repository, o.Branch)
	switch {
	case !ok:
		return forgeUnknown
	case pr == nil:
		if f.pushRef(ctx, o) == o.Head {
			return forgeNotDone
		}
		return forgeUnknown
	case f.openAt(*pr, o) && pr.forgeText.same(o.Approved):
		return forgeDone
	default:
		// A closed PR or different text on this branch is not ours to replace; the hold surfaces it.
		return forgeUnknown
	}
}

func (f *forgeBroker) openPR(ctx context.Context, o forgeOperation) bool {
	payload, _ := json.Marshal(map[string]any{"title": o.Approved.Title, "body": *o.Approved.Body,
		"head": forkOwner(o.Fork) + ":" + o.Branch, "base": o.Base, "maintainer_can_modify": false})
	response, err := f.github(context.WithoutCancel(ctx), f.pat, http.MethodPost, "/repos/"+o.Repository+"/pulls", payload)
	if err != nil {
		return false
	}
	response.Body.Close()
	return forgeHTTPRejection(response.StatusCode)
}
