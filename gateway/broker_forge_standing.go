package main

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const (
	forgeStandingAction = "standing"
	approvalRequired    = "approval_required"
)

type ownerStanding struct {
	Kinds    []string `json:"kinds"`
	Authors  []int64  `json:"authors"`
	DailyCap *int64   `json:"dailyCap,omitempty"`
}

func (s ownerStanding) valid() bool {
	if len(s.Kinds) == 0 || len(s.Kinds) > 5 || len(s.Authors) == 0 || len(s.Authors) > maxEntryItems ||
		(s.DailyCap != nil && (*s.DailyCap < 1 || *s.DailyCap > ownerSafeInteger)) {
		return false
	}
	for _, kind := range s.Kinds {
		switch kind {
		case "pr_opened", "pr_updated", "pr_closed", "check_failed", "comment":
		default:
			return false
		}
	}
	return !slices.ContainsFunc(s.Authors, func(id int64) bool { return id < 1 || id > ownerSafeInteger })
}

type standingUse struct {
	EntryID   string    `json:"inbox_entry_id"`
	MandateID string    `json:"mandate_id"`
	At        time.Time `json:"at"`
}

// The caller holds both forge and owner locks until the operation intent is saved and sent.
func (f *forgeBroker) authorizeStanding(d *ownerDevices, p ownerApproval, scope forgeScope, now time.Time) (*standingUse, string) {
	if scope.MandateID != p.MandateID || scope.MandateVersion != p.Version || !validDigest(scope.InboxEntryID) {
		return nil, approvalRequired
	}
	m, saved, failure := d.loadMandate(p.MandateID)
	if failure != nil {
		return nil, "forge_unavailable"
	}
	if m.Standing == nil || saved.State != "" || !d.activeMandate(m, saved, now) || !m.coversApproval(p) {
		return nil, approvalRequired
	}
	var trigger publishedEvent
	err := readBrokerJSON(filepath.Join(f.ledger, publishedEventName(scope.InboxEntryID)), &trigger)
	if errors.Is(err, os.ErrNotExist) {
		return nil, approvalRequired
	}
	if err != nil {
		return nil, "forge_unavailable"
	}
	// Account IDs are per instance: a GitHub event never vouches for a GitLab author, nor one instance for another.
	instance, _, _ := m.forgeBinding()
	if trigger.Source != instance || !strings.EqualFold(trigger.Repository, m.Repository) || trigger.Thread != m.Thread ||
		!slices.Contains(m.Standing.Authors, trigger.Author) ||
		!slices.ContainsFunc(trigger.Kinds, func(k string) bool { return slices.Contains(m.Standing.Kinds, k) }) ||
		(p.Operation == "merge" && trigger.Head != p.Head) {
		return nil, approvalRequired
	}
	if refusal := f.standingBudget(p, m.Standing, scope.InboxEntryID, now); refusal != "" {
		return nil, refusal
	}
	return &standingUse{scope.InboxEntryID, p.MandateID, now.UTC()}, ""
}

func (f *forgeBroker) standingBudget(p ownerApproval, rule *ownerStanding, id string, now time.Time) string {
	entries, err := os.ReadDir(f.ledger)
	if err != nil {
		return "forge_unavailable"
	}
	// shortcut: scan operation records; index standing use when ledger retention makes scans costly.
	start := now.UTC().Truncate(24 * time.Hour)
	var daily int64
	for _, item := range entries {
		if !strings.HasPrefix(item.Name(), "forge-") {
			continue
		}
		var prior forgeEntry
		if f.readEntry(item.Name(), &prior) != nil {
			return "forge_unavailable"
		}
		s := prior.Standing
		if s == nil || prior.Operation.Kind != p.Operation {
			continue
		}
		if s.EntryID == id {
			return approvalRequired
		}
		if rule.DailyCap != nil && s.MandateID == p.MandateID && !s.At.Before(start) && s.At.Before(start.Add(24*time.Hour)) {
			daily++
			if daily >= *rule.DailyCap {
				return approvalRequired
			}
		}
	}
	return ""
}
