package main

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"time"
)

const gitLabParentOverlap = 2 * time.Minute

type gitlabNote struct {
	ID         int64
	Body, Type string
	System     bool
	Created    time.Time `json:"created_at"`
	Updated    time.Time `json:"updated_at"`
	Author     struct {
		ID       int64
		Username string
	}
}

var gitLabNoteKinds = [...]string{"merge_requests", "issues"}

type gitlabNoteBackfill struct {
	Through    time.Time `json:"through"`
	Kind       int       `json:"kind"`
	ParentPage int       `json:"parent_page"`
	ParentIID  int64     `json:"parent_iid,omitempty"`
	NotePage   int       `json:"note_page"`
}

func (b gitlabNoteBackfill) valid() bool {
	return !b.Through.IsZero() && b.Kind >= 0 && b.Kind < len(gitLabNoteKinds) &&
		b.ParentPage > 0 && b.NotePage > 0 && b.ParentIID >= 0 && (b.NotePage == 1 || b.ParentIID > 0)
}

func (s *gitlabSource) pollNotes(ctx context.Context, project, repo string, prior *time.Time, resume *gitlabNoteBackfill) ([]Observation, *time.Time, *gitlabNoteBackfill, error) {
	cursor := gitlabNoteBackfill{ParentPage: 1, NotePage: 1}
	if resume != nil {
		cursor = *resume
	}
	order, sort := "updated_at", "desc"
	if prior == nil {
		// Edits and newly created objects should not reorder pages already read.
		order, sort = "created_at", "asc"
	}
	var duplicate bool
	var observations []Observation
	seenNotes := make(map[int64]bool)
	indices := make(map[int64]int)
	for ; cursor.Kind < len(gitLabNoteKinds); cursor.Kind++ {
		kind := gitLabNoteKinds[cursor.Kind]
		endpoint := project + "/" + kind
		query := url.Values{"state": {"all"}, "scope": {"all"}, "order_by": {order}, "sort": {sort}}
		if prior != nil {
			// GitLab may skip touching a parent updated less than a minute ago.
			query.Set("updated_after", prior.Add(-gitLabParentOverlap).UTC().Format(time.RFC3339))
		}
		type parent struct{ IID int64 }
		seenParents := make(map[int64]bool)
		err := gitLabPagesFrom(ctx, s, endpoint, query, cursor.ParentPage, func(parents []parent, h http.Header, page int) error {
			if cursor.Through.IsZero() {
				// Changes that move to a page already read belong to the next scan.
				date, err := http.ParseTime(h.Get("Date"))
				if err != nil || date.IsZero() {
					return pollStatus("GitLab comment scan needs a valid server Date")
				}
				cursor.Through = date.UTC()
				if prior != nil && prior.After(cursor.Through) {
					cursor.Through = *prior
				}
			}
			if cursor.ParentIID != 0 {
				i := slices.IndexFunc(parents, func(p parent) bool { return p.IID == cursor.ParentIID })
				if i < 0 {
					cursor.NotePage = 1
				} else if cursor.NotePage > 1 {
					parents = parents[i:]
				} else {
					parents = parents[i+1:]
				}
			}
			for _, parent := range parents {
				if parent.IID <= 0 {
					return errGitLabResponse
				}
				if seenParents[parent.IID] {
					duplicate = true
					continue
				}
				seenParents[parent.IID] = true
				number := strconv.FormatInt(parent.IID, 10)
				path := kind + "/" + number
				query := url.Values{"order_by": {order}, "sort": {sort}}
				err := gitLabPagesFrom(ctx, s, endpoint+"/"+number+"/notes", query, cursor.NotePage, func(notes []gitlabNote, _ http.Header, notePage int) error {
					for _, note := range notes {
						if note.ID <= 0 || note.Created.IsZero() || note.Updated.Before(note.Created) {
							return errGitLabResponse
						}
						if seenNotes[note.ID] {
							duplicate = true
						}
						seenNotes[note.ID] = true
						if prior != nil && note.Updated.Before(*prior) {
							return stopGitLabPages
						}
						if note.System || note.Type == "DiffNote" || note.Type == "LegacyDiffNote" {
							continue
						}
						if i, ok := indices[note.ID]; ok {
							if note.Updated.After(observations[i].commentUpdated) {
								observations[i] = s.noteObservation(repo, path, note)
							}
							continue
						}
						indices[note.ID] = len(observations)
						observations = append(observations, s.noteObservation(repo, path, note))
					}
					cursor.ParentIID, cursor.NotePage = parent.IID, notePage+1
					return nil
				})
				if err != nil {
					return err
				}
				cursor.ParentIID, cursor.NotePage = parent.IID, 1
			}
			cursor.ParentPage, cursor.ParentIID = page+1, 0
			return nil
		})
		if err == errGitLabLimit && prior == nil && cursor.valid() {
			return observations, nil, &cursor, nil
		}
		if err != nil {
			return nil, prior, resume, err
		}
		cursor.ParentPage, cursor.ParentIID, cursor.NotePage = 1, 0, 1
	}
	if duplicate {
		return observations, prior, resume, nil
	}
	return observations, &cursor.Through, nil, nil
}

func (s *gitlabSource) noteObservation(repo, path string, note gitlabNote) Observation {
	id := strconv.FormatInt(note.ID, 10)
	parent := s.config.BaseURL + "/" + repo + "/-/" + path
	var author *Author
	if note.Author.ID > 0 && note.Author.Username != "" {
		author = &Author{ID: note.Author.ID, Login: note.Author.Username, Edited: note.Updated.After(note.Created)}
	}
	var blocks gitlabMentionBlocks
	mentions, truncated := commentMentions(note.Body, gitlabMentionHandle, blocks.skip)
	updated := note.Updated.UTC()
	return Observation{
		ObjectKind: "comment", ObjectID: id, Thread: s.Name() + ":" + repo + "/" + path,
		Kinds: []string{"comment"}, URL: parent + "#note_" + id, Author: author,
		Mentions: mentions, MentionsTruncated: truncated,
		Snapshot: Snapshot{CommentBody: note.Body, Parent: parent}, commentUpdated: updated, commentRevision: digest(updated),
	}
}
