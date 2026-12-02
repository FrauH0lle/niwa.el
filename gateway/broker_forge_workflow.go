package main

import (
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"
)

var (
	workflowMarker  = regexp.MustCompile(`(^|[^a-zA-Z0-9_-])\$\{\{[ \t]*inputs\.niwa_op[ \t]*\}\}($|[^a-zA-Z0-9_-])`)
	dispatchUnready = forgeAppIssue{409, "workflow_not_ready", "Verify the workflow at its signed ref: it must declare the signed inputs and use niwa_op in run-name. A reviewed revision requires an immutable release tag."}
)

func (s ownerWorkflowScope) qualifiedRef() string {
	if s.RefKind == "tag" {
		return "refs/tags/" + s.Ref
	}
	return "refs/heads/" + s.Ref
}

func (g *githubForge) checkWorkflow(ctx context.Context, token, repository string, scope ownerWorkflowScope) error {
	apiRepo := "/repos/" + repository
	if scope.RefMode == "reviewed" {
		var release struct {
			Tag       string `json:"tag_name"`
			Draft     bool   `json:"draft"`
			Immutable bool   `json:"immutable"`
		}
		if g.appJSON(ctx, token, http.MethodGet, apiRepo+"/releases/tags/"+url.PathEscape(scope.Ref), nil, 200, &release) != 200 ||
			release.Tag != scope.Ref || release.Draft || !release.Immutable {
			return dispatchUnready
		}
	}
	var file struct {
		Type, Encoding, Content string
	}
	path := apiRepo + "/contents/.github/workflows/" + scope.Workflow + "?ref=" + url.QueryEscape(scope.qualifiedRef())
	if g.appJSON(ctx, token, http.MethodGet, path, nil, 200, &file) != 200 || file.Type != "file" || file.Encoding != "base64" ||
		len(file.Content) > 96<<10 {
		return dispatchUnready
	}
	data, err := base64.StdEncoding.DecodeString(file.Content)
	if err != nil || len(data) > 64<<10 || !scope.matchesWorkflow(string(data)) {
		return dispatchUnready
	}
	return nil
}

func (s ownerWorkflowScope) matchesWorkflow(data string) bool {
	var workflow struct {
		Name string `yaml:"run-name"`
		On   struct {
			Dispatch struct {
				Inputs map[string]struct {
					Type    string
					Options []string
				} `yaml:"inputs"`
			} `yaml:"workflow_dispatch"`
		} `yaml:"on"`
	}
	dec := yaml.NewDecoder(strings.NewReader(data))
	if dec.Decode(&workflow) != nil || dec.Decode(new(yaml.Node)) != io.EOF || !workflowMarker.MatchString(workflow.Name) {
		return false
	}
	declared := workflow.On.Dispatch.Inputs
	if declared["niwa_op"].Type != "string" || len(declared) != len(*s.Inputs)+1 {
		return false
	}
	for key, value := range *s.Inputs {
		choices, ok := value.([]any)
		if !ok {
			choices = []any{value}
		}
		input := declared[key]
		for _, chosen := range choices {
			if !dispatchInputType(input.Type, input.Options, chosen) {
				return false
			}
		}
	}
	return true
}

func dispatchInputType(kind string, options []string, value any) bool {
	switch v := value.(type) {
	case bool:
		return kind == "boolean"
	case int64:
		return kind == "number"
	case string:
		return kind == "string" || kind == "environment" || kind == "choice" && slices.Contains(options, v)
	}
	return false
}

func (o forgeOperation) workflowPath() string {
	return "/repos/" + o.Repository + "/actions/workflows/" + o.Dispatch.Workflow
}

// checkMerge is a no-op: the App's repository policy check runs when its token is minted.
func (g *githubForge) checkMerge(context.Context, string, forgeOperation) error { return nil }

func (g *githubForge) dispatchActor(ctx context.Context, _ string) string {
	jwt, err := g.app.jwt(g.now())
	if err != nil {
		return ""
	}
	var app struct {
		ID   int64  `json:"id"`
		Slug string `json:"slug"`
	}
	if g.appJSON(ctx, jwt, http.MethodGet, "/app", nil, 200, &app) != 200 || app.ID != g.app.id ||
		strings.Contains(app.Slug, "[") || !ownerAuthor.MatchString(app.Slug) {
		return ""
	}
	return app.Slug + "[bot]"
}

func (g *githubForge) sendDispatch(ctx context.Context, token string, e *forgeEntry) {
	o := e.Operation
	inputs := maps.Clone(*o.Dispatch.Inputs)
	inputs["niwa_op"] = o.dispatchMarker()
	var result struct {
		RunID int64 `json:"workflow_run_id"`
	}
	status := g.appJSON(ctx, token, http.MethodPost, o.workflowPath()+"/dispatches",
		map[string]any{"ref": o.Dispatch.qualifiedRef(), "inputs": inputs, "return_run_details": true}, 200, &result)
	if status == 200 && result.RunID > 0 {
		e.Dispatch.RunID, e.State = result.RunID, forgeDone
	} else if forgeHTTPRejection(status) {
		e.State = forgeNotDone
	}
}

func (g *githubForge) observeDispatch(ctx context.Context, token string, e *forgeEntry) {
	e.State = forgeUnknown
	ev := e.Dispatch
	query := url.Values{"event": {"workflow_dispatch"}, "actor": {ev.Actor}, "created": {">=" + ev.Started.Format(time.RFC3339)}, "per_page": {fmt.Sprint(dispatchRunLimit)}}
	var list struct {
		Total *int `json:"total_count"`
		Runs  []struct {
			ID      int64     `json:"id"`
			Event   string    `json:"event"`
			Title   string    `json:"display_title"`
			Created time.Time `json:"created_at"`
			Actor   struct{ Login string }
		} `json:"workflow_runs"`
	}
	if g.appJSON(ctx, token, http.MethodGet, e.Operation.workflowPath()+"/runs?"+query.Encode(), nil, 200, &list) != 200 || len(list.Runs) > dispatchRunLimit {
		return
	}
	marker := regexp.MustCompile(`(^|[^a-zA-Z0-9_-])` + e.Operation.dispatchMarker() + `($|[^a-zA-Z0-9_-])`)
	ev.Candidates = nil
	var matches []int64
	for _, run := range list.Runs {
		if run.ID <= 0 || run.Event != "workflow_dispatch" || !strings.EqualFold(run.Actor.Login, ev.Actor) || run.Created.Before(ev.Started) {
			continue
		}
		ev.Candidates = append(ev.Candidates, run.ID)
		if marker.MatchString(run.Title) {
			matches = append(matches, run.ID)
		}
	}
	if len(matches) == 1 && list.Total != nil && *list.Total == len(list.Runs) {
		ev.RunID, ev.Candidates, e.State = matches[0], nil, forgeDone
	}
}
