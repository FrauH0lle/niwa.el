package main

import (
	"encoding/json"
	"os"
	"slices"
	"testing"
)

func TestForgeMentionFixtures(t *testing.T) {
	data, err := os.ReadFile("testdata/contract/forge-mentions.json")
	if err != nil {
		t.Fatal(err)
	}
	var fixtures []struct {
		Name, Body     string
		GitHub, GitLab []string
	}
	if err := json.Unmarshal(data, &fixtures); err != nil || len(fixtures) == 0 {
		t.Fatalf("invalid mention fixtures: %v", err)
	}
	for _, fixture := range fixtures {
		t.Run(fixture.Name, func(t *testing.T) {
			var github githubMentionBlocks
			var gitlab gitlabMentionBlocks
			for _, tc := range []struct {
				forge  string
				handle func(string) (int, bool)
				skip   func(string, bool) bool
				want   []string
			}{
				{"GitHub", githubMentionHandle, github.skip, fixture.GitHub},
				{"GitLab", gitlabMentionHandle, gitlab.skip, fixture.GitLab},
			} {
				got, truncated := commentMentions(fixture.Body, tc.handle, tc.skip)
				if !slices.Equal(got, tc.want) || truncated {
					t.Errorf("%s: got %v (truncated=%v), want %v", tc.forge, got, truncated, tc.want)
				}
			}
		})
	}
}
