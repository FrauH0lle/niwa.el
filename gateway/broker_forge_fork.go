package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path"
	"strings"
)

// forgeFork creates the configured bot fork; a repository policy that permits push permits it.
const forgeFork = "fork"

// observeFork reports whether the configured fork exists as the agent's fork of o's upstream.
func (f *forgeBroker) observeFork(ctx context.Context, a forgeProposer, o forgeOperation) string {
	_, p, ok := f.proposer(o.Instance, o.Repository)
	if !ok {
		return forgeUnknown
	}
	return a.forkState(ctx, o.Repository, p)
}

func (g *githubForge) forkState(ctx context.Context, repo string, p forgeRepository) string {
	var up, fork githubRepo
	if g.readRepo(ctx, repo, &up) != 200 || up.ID <= 0 {
		return forgeUnknown
	}
	switch g.readRepo(ctx, p.Fork, &fork) {
	case 404:
		return forgeNotDone
	case 200:
		if strings.EqualFold(fork.FullName, p.Fork) && isTrue(fork.Fork) && fork.Owner.ID == p.AgentID &&
			fork.Parent != nil && fork.Parent.ID == up.ID {
			return forgeDone
		}
	}
	return forgeUnknown
}

func (g *githubForge) createFork(ctx context.Context, o forgeOperation) bool {
	payload, _ := json.Marshal(map[string]any{"name": path.Base(o.Fork), "default_branch_only": true})
	response, err := g.request(context.WithoutCancel(ctx), g.pat, http.MethodPost, "/repos/"+o.Repository+"/forks", payload)
	if err != nil {
		return false
	}
	response.Body.Close()
	return forgeHTTPRejection(response.StatusCode)
}

func (g *gitlabForge) forkState(ctx context.Context, repo string, p forgeRepository) string {
	up, status := g.project(ctx, repo)
	if status != 200 {
		return forgeUnknown
	}
	switch fork, status := g.project(ctx, p.Fork); {
	case status == 404:
		return forgeNotDone
	case status == 200 && fork.ForkedFrom != nil && fork.ForkedFrom.ID == up.ID:
		return forgeDone
	}
	return forgeUnknown
}

func (g *gitlabForge) createFork(ctx context.Context, o forgeOperation) bool {
	up, status := g.project(ctx, o.Repository)
	if status != 200 {
		return true // nothing was sent
	}
	name := path.Base(o.Fork)
	payload, _ := json.Marshal(map[string]string{"namespace_path": forkOwner(o.Fork), "path": name, "name": name})
	return g.writeRejected(ctx, http.MethodPost, fmt.Sprintf("/projects/%d/fork", up.ID), payload)
}
