package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
)

var (
	appBypassUnverified = forgeAppIssue{503, "app_bypass_unverified", "Give the gateway visibility into this repository's ruleset and branch protection bypasses."}
	appRulesetBypass    = forgeAppIssue{409, "app_ruleset_bypass", "Remove the GitHub App from the repository's ruleset bypass lists (including inherited rulesets)."}
	appProtectionBypass = forgeAppIssue{409, "app_protection_bypass", "Remove the GitHub App from the repository's branch protection bypass lists."}
)

func (f *forgeBroker) checkAppBypass(ctx context.Context, token, apiRepo, owner, repo string) error {
	for page := 1; page <= 10; page++ {
		var rulesets []struct{ ID int64 }
		path := fmt.Sprintf("%s/rulesets?includes_parents=true&per_page=100&page=%d", apiRepo, page)
		if f.appJSON(ctx, token, http.MethodGet, path, nil, 200, &rulesets) != 200 || rulesets == nil || len(rulesets) > 100 {
			return appBypassUnverified
		}
		for _, ruleset := range rulesets {
			if ruleset.ID <= 0 {
				return appBypassUnverified
			}
			var rule struct {
				ID          int64
				Enforcement string
				Current     string `json:"current_user_can_bypass"`
				Actors      []struct {
					ID   int64  `json:"actor_id"`
					Type string `json:"actor_type"`
				} `json:"bypass_actors"`
			}
			path := fmt.Sprintf("%s/rulesets/%d?includes_parents=true", apiRepo, ruleset.ID)
			if f.appJSON(ctx, token, http.MethodGet, path, nil, 200, &rule) != 200 || rule.ID != ruleset.ID {
				return appBypassUnverified
			}
			switch rule.Current {
			case "always", "pull_requests_only", "exempt":
				return appRulesetBypass
			case "never", "":
			default:
				return appBypassUnverified
			}
			// An inactive rule reporting no effective bypass doesn't rule out a latent bypass entry.
			if rule.Actors == nil && (rule.Current != "never" || rule.Enforcement != "active") {
				return appBypassUnverified
			}
			for _, actor := range rule.Actors {
				switch actor.Type {
				case "Integration":
					if actor.ID <= 0 {
						return appBypassUnverified
					}
					if actor.ID == f.app.id {
						return appRulesetBypass
					}
				case "OrganizationAdmin", "RepositoryRole", "Team", "DeployKey", "User":
				default:
					return appBypassUnverified
				}
			}
		}
		if len(rulesets) < 100 {
			return f.checkAppBranchProtection(ctx, token, owner, repo)
		}
	}
	return appBypassUnverified
}

// Branch protection rules include wildcard rules even when no existing branch matches.
const appProtectionQuery = `query($owner:String!,$repo:String!,$after:String) {
  repository(owner:$owner,name:$repo) {
    branchProtectionRules(first:25,after:$after) {
      pageInfo { hasNextPage endCursor }
      nodes {
        bypassPullRequestAllowances(first:100) {
          pageInfo { hasNextPage }
          nodes { actor { __typename ... on App { databaseId } } }
        }
        bypassForcePushAllowances(first:100) {
          pageInfo { hasNextPage }
          nodes { actor { __typename ... on App { databaseId } } }
        }
      }
    }
  }
}`

func (f *forgeBroker) checkAppBranchProtection(ctx context.Context, token, owner, repo string) error {
	type pageInfo struct {
		HasNext *bool  `json:"hasNextPage"`
		Cursor  string `json:"endCursor"`
	}
	type allowances struct {
		Page  pageInfo `json:"pageInfo"`
		Nodes []struct {
			Actor struct {
				Type string `json:"__typename"`
				ID   int64  `json:"databaseId"`
			}
		}
	}
	var after *string
	for page := 0; page < 10; page++ {
		payload := map[string]any{"query": appProtectionQuery, "variables": map[string]any{"owner": owner, "repo": repo, "after": after}}
		var output struct {
			Errors []json.RawMessage
			Data   struct {
				Repository struct {
					Rules struct {
						Page  pageInfo `json:"pageInfo"`
						Nodes []struct {
							PullRequest allowances `json:"bypassPullRequestAllowances"`
							ForcePush   allowances `json:"bypassForcePushAllowances"`
						}
					} `json:"branchProtectionRules"`
				}
			}
		}
		rules := &output.Data.Repository.Rules
		if f.appJSON(ctx, token, http.MethodPost, "/graphql", payload, 200, &output) != 200 || len(output.Errors) != 0 || rules.Nodes == nil || rules.Page.HasNext == nil {
			return appBypassUnverified
		}
		for _, rule := range rules.Nodes {
			for _, list := range []allowances{rule.PullRequest, rule.ForcePush} {
				// shortcut: refuse truncated lists; paginate per-rule allowances if repositories need more than 100 actors.
				if list.Nodes == nil || list.Page.HasNext == nil || *list.Page.HasNext {
					return appBypassUnverified
				}
				for _, node := range list.Nodes {
					switch node.Actor.Type {
					case "App":
						if node.Actor.ID <= 0 {
							return appBypassUnverified
						}
						if node.Actor.ID == f.app.id {
							return appProtectionBypass
						}
					case "User", "Team":
					default:
						return appBypassUnverified
					}
				}
			}
		}
		if !*rules.Page.HasNext {
			return nil
		}
		if rules.Page.Cursor == "" || after != nil && *after == rules.Page.Cursor {
			return appBypassUnverified
		}
		after = &rules.Page.Cursor
	}
	return appBypassUnverified
}
