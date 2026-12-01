package main

import (
	"context"
	"errors"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const githubCommentOverlap = time.Minute

type githubComment struct {
	ID          int64
	Body        string
	HTMLURL     string    `json:"html_url"`
	Created     time.Time `json:"created_at"`
	Updated     time.Time `json:"updated_at"`
	Association string    `json:"author_association"`
	User        *struct {
		ID          int64
		Login, Type string
	}
}

func (c githubComment) observation(repo string) (Observation, error) {
	invalid := errors.New("invalid GitHub conversation comment")
	id := strconv.FormatInt(c.ID, 10)
	u, err := url.Parse(c.HTMLURL)
	if err != nil || c.ID <= 0 || c.Created.IsZero() || c.Updated.Before(c.Created) ||
		u.Scheme != "https" || u.Host != "github.com" || u.User != nil || u.RawQuery != "" || u.Fragment != "issuecomment-"+id {
		return Observation{}, invalid
	}
	// GitHub's issue_url refers to /issues/N for both kinds of parent.
	parts := strings.SplitN(strings.TrimPrefix(u.Path, "/"), "/", 4)
	if len(parts) != 4 || !strings.EqualFold(parts[0]+"/"+parts[1], repo) || (parts[2] != "issues" && parts[2] != "pull") {
		return Observation{}, invalid
	}
	number, err := strconv.ParseInt(parts[3], 10, 64)
	if err != nil || number <= 0 || strconv.FormatInt(number, 10) != parts[3] {
		return Observation{}, invalid
	}
	path := repo + "/" + parts[2] + "/" + parts[3]
	parent := "https://github.com/" + path
	var author *Author
	if u := c.User; u != nil && u.ID > 0 && u.Login != "" && u.Type != "" && !strings.EqualFold(u.Login, "ghost") {
		author = &Author{ID: u.ID, Login: u.Login, Type: u.Type, Association: c.Association, Edited: c.Updated.After(c.Created)}
	}
	var blocks githubMentionBlocks
	mentions, truncated := commentMentions(c.Body, githubMentionHandle, blocks.skip)
	return Observation{
		ObjectKind: "comment", ObjectID: id, Thread: defaultSourceName + ":" + path,
		Kinds: []string{"comment"}, URL: parent + "#issuecomment-" + id, Author: author,
		Mentions: mentions, MentionsTruncated: truncated,
		Snapshot: Snapshot{CommentBody: c.Body, Parent: parent}, commentUpdated: c.Updated.UTC(),
	}, nil
}

func (s *githubSource) pollComments(ctx context.Context, repo string, prior *time.Time) ([]Observation, *time.Time, error) {
	query := url.Values{"per_page": {"100"}, "sort": {"updated"}, "direction": {"desc"}}
	// A comment that moves ahead of a page already read has just been updated.
	// Checkpoint the scan start, not the newest row, so the next scan can see it.
	through := s.now().UTC().Truncate(time.Second)
	if prior != nil {
		query.Set("since", prior.Add(-githubCommentOverlap).Format(time.RFC3339))
		if prior.After(through) {
			through = *prior
		}
	}
	rows, err := githubList[githubComment](ctx, s, "/repos/"+repo+"/issues/comments", query)
	if err != nil {
		return nil, nil, err
	}
	next := &through
	var observations []Observation
	indices := make(map[int64]int, len(rows))
	for _, row := range rows {
		ob, err := row.observation(repo)
		if err != nil {
			return nil, nil, err
		}
		if i, ok := indices[row.ID]; ok {
			// Offset pages shifted or reordered; retry the same window for missed rows.
			next = prior
			if !row.Updated.Before(observations[i].commentUpdated) {
				observations[i] = ob
			}
			continue
		}
		indices[row.ID] = len(observations)
		observations = append(observations, ob)
	}
	return observations, next, nil
}
