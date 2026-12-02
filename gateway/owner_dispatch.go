package main

import (
	"encoding/json"
	"regexp"
	"slices"
	"strings"
)

var gitlabVariable = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,63}$`)

type ownerWorkflowScope struct {
	Workflow string          `json:"workflow,omitempty"` // absent on GitLab: a pipeline runs the project's CI configuration
	Ref      string          `json:"ref"`
	RefKind  string          `json:"refKind"`
	RefMode  string          `json:"refMode"`
	Inputs   *map[string]any `json:"inputs"`
}

func (p ownerApproval) dispatchScope() ownerWorkflowScope {
	return ownerWorkflowScope{p.Workflow, p.Ref, p.RefKind, p.RefMode, p.Inputs}
}

func (p ownerApproval) dispatchFieldsEmpty() bool {
	return p.Workflow == "" && p.Ref == "" && p.RefKind == "" && p.RefMode == "" && p.Inputs == nil
}

func (p ownerApproval) validDispatch(gitlab bool) bool {
	if p.Kind == "approval" {
		return len(p.Workflows) == 0 && p.dispatchScope().validFor(gitlab, false)
	}
	if !p.dispatchFieldsEmpty() || len(p.Workflows) == 0 || len(p.Workflows) > 8 {
		return false
	}
	for i, scope := range p.Workflows {
		if !scope.validFor(gitlab, true) || slices.ContainsFunc(p.Workflows[:i], scope.sameTarget) {
			return false
		}
	}
	return true
}

func ownerScalar(value any) (any, bool) {
	switch v := value.(type) {
	case bool:
		return v, true
	case string:
		return v, ownerInputText.MatchString(v)
	case json.Number:
		n, err := v.Int64()
		return n, err == nil && n >= -ownerSafeInteger && n <= ownerSafeInteger
	}
	return nil, false
}

// validFor checks a dispatch scope for the forge kind. A GitLab pipeline runs on a protected branch
// (shortcut: no tags or reviewed refs; add them with a protected-tag guard) with string variables only.
func (s ownerWorkflowScope) validFor(gitlab, choices bool) bool {
	if !gitlab {
		return ownerWorkflow.MatchString(s.Workflow) && s.valid(choices)
	}
	if s.Workflow != "" || s.RefKind != "branch" || s.RefMode != "evolving" || !s.valid(choices) {
		return false
	}
	for key, value := range *s.Inputs {
		values, ok := value.([]any)
		if !ok {
			values = []any{value}
		}
		if !gitlabVariable.MatchString(key) || slices.ContainsFunc(values, func(v any) bool { _, text := v.(string); return !text }) {
			return false
		}
	}
	return true
}

func (s ownerWorkflowScope) valid(choices bool) bool {
	if !validOwnerRef(s.Ref) ||
		(s.RefKind != "branch" && s.RefKind != "tag") ||
		(s.RefMode != "evolving" && !(s.RefMode == "reviewed" && s.RefKind == "tag")) || s.Inputs == nil || len(*s.Inputs) > 9 {
		return false
	}
	seen := map[string]bool{"niwa_op": true}
	for key, value := range *s.Inputs {
		folded := strings.ToLower(key)
		if !ownerInput.MatchString(key) || seen[folded] {
			return false
		}
		seen[folded] = true
		if values, ok := value.([]any); ok {
			if !choices || len(values) == 0 || len(values) > 16 {
				return false
			}
			for i, v := range values {
				scalar, ok := ownerScalar(v)
				if !ok || slices.Contains(values[:i], scalar) {
					return false
				}
				values[i] = scalar
			}
		} else if scalar, ok := ownerScalar(value); ok {
			(*s.Inputs)[key] = scalar
		} else {
			return false
		}
	}
	return true
}

func (s ownerWorkflowScope) sameTarget(other ownerWorkflowScope) bool {
	return s.Workflow == other.Workflow && s.Ref == other.Ref && s.RefKind == other.RefKind
}

func (s ownerWorkflowScope) within(scope ownerWorkflowScope) bool {
	if !s.sameTarget(scope) || s.RefMode != scope.RefMode || len(*s.Inputs) != len(*scope.Inputs) {
		return false
	}
	for key, chosen := range *s.Inputs {
		allowed := (*scope.Inputs)[key]
		if values, enum := allowed.([]any); enum {
			if !slices.Contains(values, chosen) {
				return false
			}
		} else if allowed != chosen {
			return false
		}
	}
	return true
}
