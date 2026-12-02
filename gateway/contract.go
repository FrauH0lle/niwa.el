package main

import (
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode/utf8"
)

const schema = 1

const (
	maxEntryBytes   = 512 * 1024
	maxEntryItems   = 128
	maxSnapshotText = 64 * 1024
)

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
	commentUpdated       time.Time
	commentRevision      string
}

func (ob Observation) changeHash() string {
	if ob.ObjectKind == "comment" {
		if ob.commentRevision != "" {
			return ob.commentRevision
		}
		return digest([]any{ob.commentUpdated, ob.Snapshot.CommentBody})
	}
	return ob.Snapshot.changeHash()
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
	finalChecks  map[string]string
	hashCI       *[2]string
}

func (s Snapshot) changeHash() string {
	// Raw poll context and job labels do not independently trigger an entry.
	ci, base := s.CIConclusion, s.MergeBaseCI
	if s.hashCI != nil {
		ci, base = s.hashCI[0], s.hashCI[1]
	}
	if ci == "unknown" {
		ci = ""
	}
	if base == "unknown" {
		base = ""
	}
	fields := []any{s.Title, s.Body, s.State, s.HeadSHA, ci, s.Behind, base, s.CommentBody}
	if len(s.finalChecks) > 0 {
		fields = append(fields, s.finalChecks)
	}
	return digest(fields)
}

func (s *Snapshot) textFields() []struct {
	name string
	text *string
} {
	return []struct {
		name string
		text *string
	}{
		{"state", &s.State}, {"head_sha", &s.HeadSHA}, {"base_ref", &s.BaseRef},
		{"ci_conclusion", &s.CIConclusion}, {"merge_base", &s.MergeBase}, {"merge_base_ci", &s.MergeBaseCI},
		{"parent", &s.Parent}, {"title", &s.Title}, {"body", &s.Body}, {"comment_body", &s.CommentBody},
	}
}

func (s Snapshot) bounded() Snapshot {
	remaining := maxSnapshotText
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
	for _, field := range s.textFields() {
		text, cut := clip(*field.text)
		*field.text = text
		if cut {
			s.Truncated = append(s.Truncated, field.name)
		}
	}
	jobs := s.FailingJobs
	s.FailingJobs = nil
	for _, job := range jobs {
		if len(s.FailingJobs) == maxEntryItems {
			s.Truncated = append(s.Truncated, "failing_jobs")
			break
		}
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

func (e entry) checkLimits() error {
	for _, list := range [][]string{e.Kinds, e.Mentions, e.Snapshot.FailingJobs, e.Snapshot.Truncated, e.Context.PendingChecks} {
		if len(list) > maxEntryItems {
			return errors.New("inbox entry exceeds collection limit")
		}
	}
	var textBytes int
	for _, field := range e.Snapshot.textFields() {
		textBytes += len(*field.text)
	}
	for _, job := range e.Snapshot.FailingJobs {
		textBytes += len(job)
	}
	if textBytes > maxSnapshotText {
		return errors.New("inbox entry exceeds snapshot text limit")
	}
	// Count the actual indented JSON and its final newline, including escape expansion.
	data, err := json.MarshalIndent(e, "", "  ")
	if err != nil || len(data)+1 > maxEntryBytes {
		return errors.New("inbox entry exceeds encoded size limit")
	}
	return nil
}

type repoStatus struct {
	LastSuccess   *time.Time `json:"last_success"`
	LastError     string     `json:"last_error"`
	RateRemaining *int       `json:"rate_remaining"`
}

type heartbeat struct {
	Version          string                  `json:"version"`
	SupportedSchemas []int                   `json:"supported_schemas"`
	StartedAt        time.Time               `json:"started_at"`
	PollInterval     string                  `json:"poll_interval"`
	CommittedThrough *time.Time              `json:"committed_through"`
	Sources          map[string]sourceStatus `json:"sources"`
	Repositories     map[string]repoStatus   `json:"repositories"`
	Broker           *brokerHeartbeat        `json:"broker,omitempty"`
}

type sourceStatus struct {
	sourceIdentity
	Version       string                `json:"version,omitempty"`
	VersionStatus string                `json:"version_status,omitempty"`
	Credential    *pollCredentialStatus `json:"credential,omitempty"`
}

type pollCredentialStatus struct {
	Status    string `json:"status"`
	ID        int64  `json:"id,omitempty"`
	ExpiresAt string `json:"expires_at"`
}
