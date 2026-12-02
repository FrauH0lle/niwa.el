package main

import (
	"context"
	"net/http"
	"net/url"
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

func (s *gitlabSource) pollNotes(ctx context.Context, project, repo string, prior *time.Time) ([]Observation, *time.Time, error) {
	var through time.Time
	var duplicate bool
	var observations []Observation
	seenNotes := make(map[int64]bool)
	indices := make(map[int64]int)
	for _, kind := range []string{"merge_requests", "issues"} {
		endpoint := project + "/" + kind
		query := url.Values{"state": {"all"}, "scope": {"all"}, "order_by": {"updated_at"}, "sort": {"desc"}}
		if prior != nil {
			// GitLab may skip touching a parent updated less than a minute ago.
			query.Set("updated_after", prior.Add(-gitLabParentOverlap).UTC().Format(time.RFC3339))
		}
		type parent struct{ IID int64 }
		seenParents := make(map[int64]bool)
		err := gitLabPages(ctx, s, endpoint, query, func(parents []parent, h http.Header) error {
			if through.IsZero() {
				// Changes that move to a page already read belong to the next scan.
				date, err := http.ParseTime(h.Get("Date"))
				if err != nil || date.IsZero() {
					return pollStatus("GitLab comment scan needs a valid server Date")
				}
				through = date.UTC()
				if prior != nil && prior.After(through) {
					through = *prior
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
				query := url.Values{"order_by": {"updated_at"}, "sort": {"desc"}}
				err := gitLabPages(ctx, s, endpoint+"/"+number+"/notes", query, func(notes []gitlabNote, _ http.Header) error {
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
					return nil
				})
				if err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return nil, nil, err
		}
	}
	if duplicate {
		return observations, prior, nil
	}
	return observations, &through, nil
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
