package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const testComments = "/repos/" + testRepo + "/issues/comments"

func commentJSON(id int, parent, body, updated, user string) string {
	return fmt.Sprintf(`{"id":%d,"html_url":"https://github.com/%s/%s#issuecomment-%d",
		"issue_url":"https://api.github.com/repos/%s/issues/31","body":%q,"user":%s,
		"author_association":"MEMBER","created_at":"2026-01-02T03:04:00Z","updated_at":%q}`,
		id, testRepo, parent, id, testRepo, body, user, updated)
}

func TestGitHubPublishesCommentEditsWithoutRepeatingOverlap(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase atomic.Int32
	const user = `{"id":42,"login":"octocat","type":"User"}`
	handler := func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "[]")
		case testComments:
			i := phase.Load()
			body := []string{"Hello @agent.", "Hello again @agent.", "Hello again @agent.", "Hello again @agent."}[i]
			updated := []string{"2026-01-02T03:04:00Z", "2026-01-02T03:04:00Z", "2026-01-02T03:04:06Z", "2026-01-02T03:04:06Z"}[i]
			fmt.Fprint(w, "["+commentJSON(1, "pull/31", body, updated, user)+"]")
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}
	var prior string
	for i := int32(0); i < 4; i++ {
		phase.Store(i)
		now := func() time.Time { return testTime.Add(time.Duration(i) * time.Second) }
		runGitHubCycle(t, githubGatewayWithComments(t, config, handler, now))
		if i == 3 {
			noGitHubEntry(t, inbox)
			continue
		}
		name, data := takeEntry(t, inbox)
		var got entry
		if err := json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		if name == prior || len(got.Kinds) != 1 || got.Kinds[0] != "comment" ||
			got.Thread != "github:"+testRepo+"/pull/31" || got.Snapshot.Parent != "https://github.com/"+testRepo+"/pull/31" ||
			got.Author == nil || *got.Author != (Author{ID: 42, Login: "octocat", Type: "User", Association: "MEMBER", Edited: i > 0}) {
			t.Fatalf("phase %d: unexpected comment entry: %s", i, data)
		}
		if fixture := map[int32]string{0: "comment-v1.json", 1: "comment-edited-v1.json"}[i]; fixture != "" {
			expected, err := os.ReadFile(filepath.Join("testdata", "contract", fixture))
			if err != nil || !bytes.Equal(expected, data) {
				t.Errorf("output differs from %s (%v):\n%s", fixture, err, data)
			}
		}
		prior = name
	}
}

func TestGitHubCommentPublishesBoundedProseMentionsAndUnknownAuthors(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase atomic.Int32
	var body strings.Builder
	body.WriteString("FYI (@Agent), ping @another. Not mail@example.com or \\@escaped.\n" +
		"> @quoted\n@still-quoted\n####### @not-a-heading\n## @owner\n\n" +
		"  ````go\n@fenced\n```\n@still-fenced\n````\n" +
		"~~~\n@tilde\n~~~\n\n" +
		"plain `@inline` and `` ` @multiline\n@still-inline `` with @Agent and @last.\n\n" +
		"    @indented\n\n" +
		"A lone ` is literal: @literal.\n")
	want := []string{"@Agent", "@another", "@owner", "@last", "@literal"}
	for i := 0; i <= 128; i++ {
		handle := fmt.Sprintf("@member-%03d", i)
		fmt.Fprintln(&body, handle)
		if len(want) < 128 {
			want = append(want, handle)
		}
	}
	g := githubGatewayWithComments(t, config, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "[]")
		case testComments:
			id, user := 11, "null"
			if phase.Load() == 1 {
				id, user = 12, `{"id":10137,"login":"ghost","type":"User"}`
			}
			fmt.Fprint(w, "["+commentJSON(id, "issues/31", body.String(), "2026-01-02T03:04:00Z", user)+"]")
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}, func() time.Time { return testTime })
	for i := int32(0); i < 2; i++ {
		phase.Store(i)
		runGitHubCycle(t, g)
		_, data := takeEntry(t, inbox)
		var got entry
		if err := json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		if got.Author != nil || got.Thread != "github:"+testRepo+"/issues/31" || got.Snapshot.CommentBody != body.String() ||
			!got.MentionsTruncated || !slices.Equal(got.Mentions, want) {
			t.Fatalf("phase %d: unexpected author or mentions (truncated=%v): %v, %v", i, got.MentionsTruncated, got.Author, got.Mentions)
		}
	}
}

func TestGitHubCommentsKeepTiesAndRecoverPageChurnAcrossRestart(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase atomic.Int32
	const linked = `<https://api.github.com/repositories/123/issues/comments?page=2>; rel="next"`
	handler := func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == testPulls {
			fmt.Fprint(w, "[]")
			return
		}
		q := r.URL.Query()
		i := phase.Load()
		wantSince := []string{"", "2026-01-02T03:03:05Z", "2026-01-02T03:03:05Z", "2026-01-02T03:03:05Z", "2026-01-02T03:06:05Z"}[i]
		if r.URL.Path != testComments || q.Get("since") != wantSince || q.Get("per_page") != "100" ||
			q.Get("sort") != "updated" || q.Get("direction") != "desc" {
			t.Errorf("unexpected phase %d comment request: %s", i, r.URL)
		}
		comment := func(id int, time, body string) string { return commentJSON(id, "issues/31", body, time, "null") }
		switch q.Get("page") {
		case "":
			if i < 3 {
				w.Header().Set("Link", linked)
				// Later an old comment is edited and jumps ahead of this page.
				fmt.Fprint(w, "["+comment(21, "2026-01-02T03:04:05Z", "one")+"]")
			} else if i == 3 {
				fmt.Fprint(w, "["+comment(23, "2026-01-02T03:06:06Z", "jumped to page one")+","+
					comment(25, "2026-01-02T03:04:05Z", "missed tie")+"]")
			} else {
				fmt.Fprint(w, "[]")
			}
		case "2":
			if i == 1 {
				http.Error(w, "unavailable", http.StatusBadGateway)
				return
			}
			if i == 0 {
				fmt.Fprint(w, "["+comment(22, "2026-01-02T03:04:05Z", "same-second tie")+"]")
			} else {
				// The jump causes a repeat of page one's row and an unseen tie.
				fmt.Fprint(w, "["+comment(21, "2026-01-02T03:04:05Z", "one")+","+comment(24, "2026-01-02T03:04:05Z", "late tie")+"]")
			}
		default:
			t.Errorf("unexpected page: %s", r.URL)
		}
	}
	for i, want := range [][]string{{"one", "same-second tie"}, nil, {"late tie"}, {"jumped to page one", "missed tie"}, nil} {
		phase.Store(int32(i))
		now := func() time.Time { return time.Date(2026, 1, 2, 3, 4+i, 5, 0, time.UTC) }
		runGitHubCycle(t, githubGatewayWithComments(t, config, handler, now))
		files, err := os.ReadDir(filepath.Join(inbox, "new"))
		if err != nil {
			t.Fatal(err)
		}
		var bodies []string
		for _, file := range files {
			path := filepath.Join(inbox, "new", file.Name())
			data, err := os.ReadFile(path)
			var got entry
			if err != nil || json.Unmarshal(data, &got) != nil {
				t.Fatalf("unreadable entry %s: %v", path, err)
			}
			bodies = append(bodies, got.Snapshot.CommentBody)
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
		}
		slices.Sort(bodies)
		if !slices.Equal(bodies, want) {
			t.Fatalf("phase %d wanted %v, got %v", i, want, bodies)
		}
	}
}
