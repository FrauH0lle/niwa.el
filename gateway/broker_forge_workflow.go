package main

import (
	"context"
	"encoding/base64"
	"io"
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

func (d *ownerDevices) checkDispatchCard(p ownerApproval) *ownerDeviceError {
	if d.forge == nil {
		return &ownerDeviceError{appUnconfigured.status, appUnconfigured.code, appUnconfigured.message}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	repo := strings.ToLower(p.Repository)
	err := d.forge.withAppToken(ctx, repo, "dispatch", func(token string) error {
		scopes := p.Workflows
		if p.Kind == "approval" {
			scopes = []ownerWorkflowScope{p.dispatchScope()}
		}
		for _, scope := range scopes {
			if err := d.forge.checkDispatchWorkflow(ctx, token, repo, scope); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		issue, ok := err.(forgeAppIssue)
		if !ok {
			issue = appUnavailable
		}
		return &ownerDeviceError{issue.status, issue.code, issue.message}
	}
	return nil
}

func (s ownerWorkflowScope) qualifiedRef() string {
	if s.RefKind == "tag" {
		return "refs/tags/" + s.Ref
	}
	return "refs/heads/" + s.Ref
}

func (f *forgeBroker) checkDispatchWorkflow(ctx context.Context, token, repository string, scope ownerWorkflowScope) error {
	apiRepo := "/repos/" + repository
	if scope.RefMode == "reviewed" {
		var release struct {
			Tag       string `json:"tag_name"`
			Draft     bool   `json:"draft"`
			Immutable bool   `json:"immutable"`
		}
		if f.appJSON(ctx, token, http.MethodGet, apiRepo+"/releases/tags/"+url.PathEscape(scope.Ref), nil, 200, &release) != 200 ||
			release.Tag != scope.Ref || release.Draft || !release.Immutable {
			return dispatchUnready
		}
	}
	var file struct {
		Type, Encoding, Content string
	}
	path := apiRepo + "/contents/.github/workflows/" + scope.Workflow + "?ref=" + url.QueryEscape(scope.qualifiedRef())
	if f.appJSON(ctx, token, http.MethodGet, path, nil, 200, &file) != 200 || file.Type != "file" || file.Encoding != "base64" ||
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
