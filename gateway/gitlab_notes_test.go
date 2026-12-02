package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"slices"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

const gitLabIssues = gitLabAPI + gitLabTestProject + "/issues"

func TestGitLabBackfillsNotesWithinPollBudget(t *testing.T) {
	const notePages = 1001
	now := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	var calls, lastPage atomic.Int32
	var failNotes atomic.Bool
	failNotes.Store(true)
	cfg := fakeGitLab(t, "lab", []int64{22}, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		q := r.URL.Query()
		w.Header().Set("Date", now.Format(http.TimeFormat))
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/version":
			fmt.Fprint(w, `{"version":"18.11.0"}`)
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api"]}`)
		case gitLabMRs:
			if q.Get("state") == "opened" {
				fmt.Fprint(w, `[{"iid":1,"state":"opened","author":{"id":22}}]`)
			} else {
				fmt.Fprint(w, `[{"iid":1}]`)
			}
		case gitLabMRs + "/1":
			fmt.Fprint(w, `{"iid":1,"title":"Bot MR","state":"opened","author":{"id":22,"username":"bot"}}`)
		case gitLabMRs + "/1/notes":
			if failNotes.Load() {
				w.WriteHeader(http.StatusBadGateway)
				return
			}
			page := 1
			if raw := q.Get("page"); raw != "" {
				page, _ = strconv.Atoi(raw)
			}
			if want := int(lastPage.Add(1)); page != want {
				t.Errorf("note page = %d, want %d", page, want)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			if page < notePages {
				w.Header().Set("X-Next-Page", strconv.Itoa(page+1))
			}
			fmt.Fprintf(w, `[{"id":%d,"body":"note %d","created_at":%q,"updated_at":%q}]`, page, page, now.Format(time.RFC3339), now.Format(time.RFC3339))
		case gitLabIssues:
			fmt.Fprint(w, `[]`)
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	g := gitLabTestGateway(t, func() time.Time { return now }, cfg)
	status := gitLabCycle(t, g).Repositories["lab:"+gitLabTestRepo]
	if got := gitLabEntries(t, g); len(got) != 1 || got[0].Snapshot.Title != "Bot MR" || status.LastError == "" {
		t.Fatalf("failed notes scan: want bot MR and diagnostic, got %d entries and status %+v", len(got), status)
	}
	failNotes.Store(false)
	calls.Store(0)
	status = gitLabCycle(t, g).Repositories["lab:"+gitLabTestRepo]
	if got, pages := calls.Load(), lastPage.Load(); got > 1000 || pages == 0 || pages >= notePages || status.LastError != "" {
		t.Fatalf("partial backfill: %d calls, %d note pages, status %+v", got, pages, status)
	}
	if got := len(gitLabEntries(t, g)); got != int(lastPage.Load())+1 {
		t.Fatalf("partial backfill published %d entries for %d note pages and one MR", got, lastPage.Load())
	}
	var err error
	g, err = openGateway(filepath.Join(filepath.Dir(g.inbox), "config.json"), nil, g.now, false)
	if err != nil {
		t.Fatal(err)
	}
	calls.Store(0)
	status = gitLabCycle(t, g).Repositories["lab:"+gitLabTestRepo]
	if got := len(gitLabEntries(t, g)); got != notePages+1 || calls.Load() > 1000 || status.LastError != "" {
		t.Fatalf("resumed backfill: %d entries, %d calls, status %+v", got, calls.Load(), status)
	}
	assertGitLabCommentCursor(t, g, now)
}

func TestGitLabPublishesNotesDespiteThrottledParentTouch(t *testing.T) {
	var phase atomic.Int32
	start := time.Date(2026, 12, 1, 0, 0, 10, 0, time.UTC)
	parentUpdated := start.Add(-5 * time.Second)
	cfg := fakeGitLab(t, "lab", nil, func(w http.ResponseWriter, r *http.Request) {
		step := phase.Load()
		serverNow := start.Add(time.Duration(step) * 20 * time.Second)
		w.Header().Set("Date", serverNow.Format(http.TimeFormat))
		q := r.URL.Query()
		order, sort := "updated_at", "desc"
		if step == 0 {
			order, sort = "created_at", "asc"
		}
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/version":
			fmt.Fprint(w, `{"version":"18.11.0"}`)
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api"]}`)
		case gitLabMRs, gitLabIssues:
			if q.Get("scope") != "all" || q.Get("state") != "all" || q.Get("order_by") != order || q.Get("sort") != sort {
				t.Errorf("wrong changed parent filters: %v", q)
			}
			wantAfter := ""
			if step > 0 {
				wantAfter = serverNow.Add(-20*time.Second - 2*time.Minute).Format(time.RFC3339)
			}
			if q.Get("updated_after") != wantAfter {
				t.Errorf("updated_after = %q, want %q (server clock)", q.Get("updated_after"), wantAfter)
			}
			if r.URL.EscapedPath() == gitLabMRs {
				fmt.Fprintf(w, `[{"id":501,"iid":7,"state":"opened","updated_at":%q}]`, parentUpdated.Format(time.RFC3339))
			} else {
				fmt.Fprintf(w, `[{"id":502,"iid":7,"state":"closed","updated_at":%q}]`, parentUpdated.Format(time.RFC3339))
			}
		case gitLabMRs + "/7/notes", gitLabIssues + "/7/notes":
			if q.Get("order_by") != order || q.Get("sort") != sort {
				t.Errorf("wrong note sort: %v", q)
			}
			if q.Get("page") != "" {
				t.Errorf("requested notes beyond cutoff: %v", q)
				w.WriteHeader(404)
				return
			}
			created := parentUpdated.Format(time.RFC3339Nano)
			if r.URL.EscapedPath() == gitLabMRs+"/7/notes" {
				body, updated := "Review @group/sub.", created
				if step > 0 {
					body, updated = "Recheck @group/sub and @group.", start.Add(5*time.Second+123*time.Millisecond).Format(time.RFC3339Nano)
					w.Header().Set("X-Next-Page", "2")
				}
				fmt.Fprintf(w, `[{"id":901,"type":"DiscussionNote","body":%q,"author":{"id":33,"username":"maintainer"},"created_at":%q,"updated_at":%q},
{"id":900,"type":"DiffNote","body":"@excluded","created_at":%q,"updated_at":%q},
{"id":899,"system":true,"body":"@excluded","created_at":%q,"updated_at":%q}]`, body, created, updated, created, created, created, created)
			} else {
				fmt.Fprintf(w, `[{"id":902,"type":null,"body":"Issue @group","author":{"id":34,"username":"reporter"},"created_at":%q,"updated_at":%q}]`, created, created)
			}
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(404)
		}
	})
	// An ahead host clock must not hide an edit on the server.
	g := gitLabTestGateway(t, func() time.Time { return start.Add(10 * time.Minute) }, cfg)
	for i, want := range []int{2, 3, 3} {
		phase.Store(int32(i))
		status := gitLabCycle(t, g)
		entries := gitLabEntries(t, g)
		if len(entries) != want || status.Repositories["lab:"+gitLabTestRepo].LastError != "" {
			t.Fatalf("step %d: got %d entries, want %d; status=%+v", i, len(entries), want, status.Repositories)
		}
	}
	for _, e := range gitLabEntries(t, g) {
		parent := cfg.BaseURL + "/" + gitLabTestRepo + "/-/"
		path, fragment, login, id, edited, mentions := "merge_requests/7", "note_901", "maintainer", int64(33), false, []string{"@group/sub"}
		switch e.Snapshot.CommentBody {
		case "Issue @group":
			path, fragment, login, id, mentions = "issues/7", "note_902", "reporter", 34, []string{"@group"}
		case "Recheck @group/sub and @group.":
			matchGitLabGolden(t, e, cfg, "note-gitlab-edited-v1.json")
			edited, mentions = true, []string{"@group/sub", "@group"}
		case "Review @group/sub.":
			matchGitLabGolden(t, e, cfg, "note-gitlab-v1.json")
		default:
			t.Fatalf("unexpected note: %+v", e)
		}
		if !slices.Equal(e.Kinds, []string{"comment"}) || e.Source != "lab" || e.Repo != gitLabTestRepo ||
			e.Thread != "lab:"+gitLabTestRepo+"/"+path || e.Snapshot.Parent != parent+path || e.URL != parent+path+"#"+fragment ||
			e.Author == nil || *e.Author != (Author{ID: id, Login: login, Edited: edited}) || !slices.Equal(e.Mentions, mentions) || e.MentionsTruncated {
			t.Fatalf("wrong note facts: %+v (author %+v)", e, e.Author)
		}
	}
}

func TestGitLabChangedParentPageChurn(t *testing.T) {
	for _, scenario := range []struct {
		name                    string
		ascending, failedPage   bool
		beforeRetry, afterRetry []string
	}{
		{"descending", false, false, []string{"note 1", "note 2", "note 3"}, []string{"late edit", "note 1", "note 2", "note 3"}},
		{"ascending negative control", true, false, []string{"note 1", "note 3"}, []string{"late edit", "note 1", "note 2", "note 3"}},
		{"failed page 2", false, true, nil, []string{"late edit", "note 1", "note 2"}},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			seed := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
			var phase, moved, firstNote atomic.Int32
			cfg := fakeGitLab(t, "lab", nil, func(w http.ResponseWriter, r *http.Request) {
				step := phase.Load()
				q := r.URL.Query()
				serverNow := seed.Add(time.Duration(step) * 10 * time.Second)
				if q.Get("page") != "" {
					serverNow = serverNow.Add(3 * time.Second)
				}
				w.Header().Set("Date", serverNow.Format(http.TimeFormat))
				switch r.URL.EscapedPath() {
				case gitLabAPI + "/version":
					fmt.Fprint(w, `{"version":"18.11.0"}`)
				case gitLabAPI + "/personal_access_tokens/self":
					fmt.Fprint(w, `{"id":22,"scopes":["read_api"]}`)
				case gitLabIssues:
					fmt.Fprint(w, `[]`)
				case gitLabMRs:
					if step == 0 {
						fmt.Fprint(w, `[]`)
						return
					}
					if q.Get("sort") != "desc" || q.Get("state") != "all" || q.Get("order_by") != "updated_at" {
						t.Errorf("unexpected parent scan: %s", r.URL)
					}
					page := 1
					if raw := q.Get("page"); raw != "" {
						page, _ = strconv.Atoi(raw)
					}
					if step == 1 && page == 2 {
						// Close and edit the parent whose note page was already read.
						moved.Store(firstNote.Load())
						if moved.Load() == 0 {
							t.Error("no note page read before the move")
						}
						if scenario.failedPage {
							w.WriteHeader(http.StatusBadGateway)
							return
						}
					}
					rows := []int32{1, 2, 3} // oldest first
					if id := moved.Load(); id != 0 {
						rows = append(slices.DeleteFunc(rows, func(row int32) bool { return row == id }), id)
					}
					order := q.Get("sort")
					if scenario.ascending {
						order = "asc"
					}
					if order == "desc" {
						slices.Reverse(rows)
					}
					if page < 1 || page > len(rows) {
						t.Errorf("unexpected page %d", page)
						w.WriteHeader(404)
						return
					}
					if page < len(rows) {
						w.Header().Set("Link", fmt.Sprintf(`<%s?page=%d>; rel="next"`, gitLabMRs, page+1))
					}
					id, state := rows[page-1], "opened"
					updated := seed.Add(time.Duration(id) * time.Second)
					if id == moved.Load() {
						state, updated = "closed", seed.Add(11*time.Second)
					}
					fmt.Fprintf(w, `[{"id":%d,"iid":%d,"state":%q,"updated_at":%q}]`, 500+id, id, state, updated.Format(time.RFC3339))
				case gitLabMRs + "/1/notes", gitLabMRs + "/2/notes", gitLabMRs + "/3/notes":
					var id int32
					fmt.Sscanf(r.URL.EscapedPath()[len(gitLabMRs):], "/%d/notes", &id)
					firstNote.CompareAndSwap(0, id)
					created := seed.Add(time.Duration(id) * time.Second)
					body, updated := fmt.Sprintf("note %d", id), created
					if id == moved.Load() {
						body, updated = "late edit", seed.Add(11*time.Second)
					}
					fmt.Fprintf(w, `[{"id":%d,"type":null,"body":%q,"created_at":%q,"updated_at":%q,"author":{"id":33,"username":"author"}}]`, 900+id, body, created.Format(time.RFC3339), updated.Format(time.RFC3339))
				default:
					t.Errorf("unexpected route %s", r.URL)
					w.WriteHeader(404)
				}
			})
			g := gitLabTestGateway(t, func() time.Time { return seed }, cfg)
			for step, want := range [][]string{nil, scenario.beforeRetry, scenario.afterRetry} {
				phase.Store(int32(step))
				status := gitLabCycle(t, g)
				if failed := status.Repositories["lab:"+gitLabTestRepo].LastError != ""; failed != (step == 1 && scenario.failedPage) {
					t.Fatalf("step %d: unexpected status %+v", step, status.Repositories)
				}
				var bodies []string
				for _, e := range gitLabEntries(t, g) {
					bodies = append(bodies, e.Snapshot.CommentBody)
					if e.Snapshot.CommentBody == "late edit" && (e.Author == nil || !e.Author.Edited) {
						t.Fatal("late edit not marked edited")
					}
				}
				slices.Sort(bodies)
				if !slices.Equal(bodies, want) {
					t.Fatalf("step %d: got notes %v, want %v", step, bodies, want)
				}
				through := seed.Add(time.Duration(step) * 10 * time.Second)
				if step == 1 && (scenario.ascending || scenario.failedPage) {
					through = seed
				}
				assertGitLabCommentCursor(t, g, through)
				if step == 1 {
					var err error
					g, err = openGateway(filepath.Join(filepath.Dir(g.inbox), "config.json"), nil, g.now, false)
					if err != nil {
						t.Fatal(err)
					}
				}
			}
		})
	}
}

func assertGitLabCommentCursor(t *testing.T, g *gateway, want time.Time) {
	t.Helper()
	var checkpoints map[string]string
	if err := readState(g.statePath("checkpoints.json"), &checkpoints); err != nil {
		t.Fatal(err)
	}
	var cursor struct{ Comments time.Time }
	if err := json.Unmarshal([]byte(checkpoints["lab:"+gitLabTestRepo]), &cursor); err != nil || !cursor.Comments.Equal(want) {
		t.Fatalf("cursor = %v (%v), want %v", cursor.Comments, err, want)
	}
}

func TestGitLabRepeatedNoteKeepsCursorAndPublishesLatestRevision(t *testing.T) {
	start := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	var phase atomic.Int32
	cfg := fakeGitLab(t, "lab", nil, func(w http.ResponseWriter, r *http.Request) {
		step := phase.Load()
		w.Header().Set("Date", start.Add(time.Duration(step)*20*time.Second).Format(http.TimeFormat))
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/version":
			fmt.Fprint(w, `{"version":"18.11.0"}`)
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api"]}`)
		case gitLabMRs:
			fmt.Fprint(w, `[]`)
		case gitLabIssues:
			fmt.Fprint(w, `[{"iid":7,"state":"opened"}]`)
		case gitLabIssues + "/7/notes":
			if step == 0 {
				fmt.Fprint(w, `[]`)
				return
			}
			body, updated := "latest version", start.Add(5*time.Second)
			if step == 1 || step == 2 {
				if r.URL.Query().Get("page") == "" {
					body, updated = "obsolete version", start
					w.Header().Set("X-Next-Page", "2")
				} else if step == 1 {
					w.WriteHeader(http.StatusBadGateway)
					return
				}
			} else {
				body = "same timestamp, different representation"
			}
			fmt.Fprintf(w, `[{"id":901,"type":null,"body":%q,"author":{"id":33,"username":"author"},"created_at":%q,"updated_at":%q}]`, body, start.Format(time.RFC3339), updated.Format(time.RFC3339))
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(404)
		}
	})
	g := gitLabTestGateway(t, func() time.Time { return start }, cfg)
	for i, want := range []int{0, 0, 1, 1} {
		phase.Store(int32(i))
		status := gitLabCycle(t, g)
		if failed := status.Repositories["lab:"+gitLabTestRepo].LastError != ""; failed != (i == 1) {
			t.Fatalf("step %d: unexpected status %+v", i, status.Repositories)
		}
		entries := gitLabEntries(t, g)
		if len(entries) != want || want == 1 && (entries[0].Snapshot.CommentBody != "latest version" || entries[0].Author == nil || !entries[0].Author.Edited) {
			t.Fatalf("step %d: unexpected entries %+v", i, entries)
		}
		through := start
		if i == 3 {
			through = start.Add(time.Minute)
		}
		assertGitLabCommentCursor(t, g, through)
	}
}
