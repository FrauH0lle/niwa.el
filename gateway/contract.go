package main

import (
	"strings"
	"time"
	"unicode/utf8"
)

const schema = 1

type Observation struct {
	ObjectKind, ObjectID string   `json:"-"`
	Thread               string   `json:"thread"`
	Kinds                []string `json:"kinds"`
	URL                  string   `json:"url"`
	Author               *Author  `json:"author"`
	Mentions             []string `json:"mentions"`
	MentionsTruncated    bool     `json:"mentions_truncated"`
	Snapshot             Snapshot `json:"snapshot"`
	Context              Facts    `json:"context"`
}

type Author struct {
	ID          int64  `json:"id"`
	Login       string `json:"login"`
	Type        string `json:"type"`
	Association string `json:"association"`
	Edited      bool   `json:"edited"`
}

type Snapshot struct {
	Title        string   `json:"title,omitempty"`
	Body         string   `json:"body,omitempty"`
	State        string   `json:"state,omitempty"`
	HeadSHA      string   `json:"head_sha,omitempty"`
	BaseRef      string   `json:"base_ref,omitempty"`
	CIConclusion string   `json:"ci_conclusion,omitempty"`
	FailingJobs  []string `json:"failing_jobs,omitempty"`
	Behind       *bool    `json:"behind,omitempty"`
	MergeBase    string   `json:"merge_base,omitempty"`
	MergeBaseCI  string   `json:"merge_base_ci,omitempty"`
	CommentBody  string   `json:"comment_body,omitempty"`
	Parent       string   `json:"parent,omitempty"`
	Truncated    []string `json:"truncated,omitempty"`
}

func (s Snapshot) changeHash() string {
	// Raw poll context and job labels do not independently trigger an entry.
	return digest([]any{s.Title, s.Body, s.State, s.HeadSHA, s.CIConclusion, s.Behind, s.MergeBaseCI, s.CommentBody})
}

func (s Snapshot) bounded() Snapshot {
	remaining := 64 * 1024
	s.Truncated = nil
	clip := func(text string) (string, bool) {
		text = strings.ToValidUTF8(text, "\uFFFD")
		if n := len(text); n <= remaining {
			remaining -= n
			return text, false
		}
		n := remaining
		for n > 0 && !utf8.RuneStart(text[n]) {
			n--
		}
		remaining -= n
		return text[:n], true
	}
	for _, field := range []struct {
		name string
		text *string
	}{
		{"state", &s.State}, {"head_sha", &s.HeadSHA}, {"base_ref", &s.BaseRef},
		{"ci_conclusion", &s.CIConclusion}, {"merge_base", &s.MergeBase}, {"merge_base_ci", &s.MergeBaseCI},
		{"parent", &s.Parent}, {"title", &s.Title}, {"body", &s.Body}, {"comment_body", &s.CommentBody},
	} {
		text, cut := clip(*field.text)
		*field.text = text
		if cut {
			s.Truncated = append(s.Truncated, field.name)
		}
	}
	jobs := s.FailingJobs
	s.FailingJobs = nil
	for _, job := range jobs {
		text, cut := clip(job)
		if text != "" {
			s.FailingJobs = append(s.FailingJobs, text)
		}
		if cut {
			s.Truncated = append(s.Truncated, "failing_jobs")
			break
		}
	}
	return s
}

type Facts struct {
	BehindBy      *int     `json:"behind_by,omitempty"`
	PendingChecks []string `json:"pending_checks,omitempty"`
}

type entry struct {
	Schema      int       `json:"schema"`
	ID          string    `json:"id"`
	Source      string    `json:"source"`
	Repo        string    `json:"repo"`
	PublishedAt time.Time `json:"published_at"`
	Observation
}

type repoStatus struct {
	LastSuccess   *time.Time `json:"last_success"`
	LastError     string     `json:"last_error"`
	RateRemaining *int       `json:"rate_remaining"`
}

type heartbeat struct {
	Version          string                `json:"version"`
	SupportedSchemas []int                 `json:"supported_schemas"`
	StartedAt        time.Time             `json:"started_at"`
	PollInterval     string                `json:"poll_interval"`
	CommittedThrough *time.Time            `json:"committed_through"`
	Repositories     map[string]repoStatus `json:"repositories"`
}
