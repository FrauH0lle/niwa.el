package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	active           = "active"
	limitReached     = "limit_reached"
	usageUnknown     = "usage_unknown"
	hostCapReached   = "host_cap_reached"
	allowanceRetired = "allowance_retired"
	maxTokenCount    = 1_000_000_000_000
	hostWindow       = 24 * time.Hour
	statusLifetime   = 30 * hostWindow
	maxHostEntries   = 100_000
)

type modelUsage struct {
	Input         int64 `json:"input_tokens"`
	CacheCreation int64 `json:"cache_creation_input_tokens"`
	CacheRead     int64 `json:"cache_read_input_tokens"`
	Output        int64 `json:"output_tokens"`
}

// Store and compare weighted usage in twentieths of a token.
func (u modelUsage) units() int64 {
	return u.Input*20 + u.CacheCreation*25 + u.CacheRead*2 + u.Output*20
}

func (u modelUsage) valid() bool {
	for _, value := range []int64{u.Input, u.CacheCreation, u.CacheRead, u.Output} {
		if value < 0 || value > maxTokenCount {
			return false
		}
	}
	return true
}

type allowanceStatus struct {
	modelUsage
	Schema        int       `json:"schema"`
	State         string    `json:"state"`
	Limit         int64     `json:"limit"`
	WeightedTotal float64   `json:"weighted_total"`
	RequestCount  uint64    `json:"request_count"`
	LastRequestAt time.Time `json:"last_request_at"`
	InFlight      bool      `json:"in_flight"`
}

type hostReservation struct {
	Units int64     `json:"units"`
	Until time.Time `json:"until"`
}

type hostSpending struct {
	Schema int                        `json:"schema"`
	Next   uint64                     `json:"next"`
	Ledger map[uint64]hostReservation `json:"ledger"`
}

type brokerSpending struct {
	mu         sync.Mutex
	statusDir  string
	ledgerPath string
	host       hostSpending
	failed     bool
	nextPrune  time.Time
}

func (s *brokerSpending) load(now time.Time) error {
	if err := os.MkdirAll(s.statusDir, 0750); err != nil {
		return errors.New("cannot create broker status directory")
	}
	if !brokerOwnedDir(s.statusDir, 0022) {
		return errors.New("broker status directory must be writable only by the gateway user")
	}
	err := readBrokerJSONLimit(s.ledgerPath, 16<<20, &s.host)
	if errors.Is(err, os.ErrNotExist) {
		s.host = hostSpending{Schema: schema, Ledger: make(map[uint64]hostReservation)}
	} else if err != nil || s.host.Schema != schema || s.host.Ledger == nil || len(s.host.Ledger) > maxHostEntries {
		return errors.New("cannot read broker spending ledger")
	}
	for id, entry := range s.host.Ledger {
		if id == 0 || id > s.host.Next || entry.Until.IsZero() || entry.Units <= 0 || entry.Units > maxTokenCount*67 {
			return errors.New("invalid broker spending ledger")
		}
	}
	if err := s.cleanStatuses(now, true); err != nil {
		return errors.New("cannot recover broker allowance statuses")
	}
	return nil
}

func (s *brokerSpending) readStatus(path string) (allowanceStatus, error) {
	var status allowanceStatus
	if err := readBrokerJSON(path, &status); err != nil {
		return status, err
	}
	switch status.State {
	case active, limitReached, usageUnknown, hostCapReached:
	default:
		return status, errors.New("invalid broker allowance state")
	}
	if status.Schema != schema || status.Limit <= 0 || status.Limit > maxTokenCount ||
		status.LastRequestAt.IsZero() || !status.modelUsage.valid() || status.InFlight && (status.State != active || status.RequestCount == 0) ||
		status.WeightedTotal != float64(status.units())/20 {
		return status, errors.New("invalid broker allowance status")
	}
	return status, nil
}

func (s *brokerSpending) writeStatus(path string, status allowanceStatus) error {
	if err := writeJSONMode(s.statusDir, path, status, 0640); err != nil {
		s.failed = true
		return err
	}
	return nil
}

func (s *brokerSpending) retiredPath(statusName string) string {
	return filepath.Join(filepath.Dir(s.ledgerPath), "model-retired-"+statusName)
}

func (s *brokerSpending) cleanStatuses(now time.Time, recover bool) error {
	entries, err := os.ReadDir(s.statusDir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".json") || !allowanceName.MatchString(strings.TrimSuffix(name, ".json")) {
			continue
		}
		path := filepath.Join(s.statusDir, name)
		status, err := s.readStatus(path)
		if err != nil {
			return err
		}
		if (recover || !status.InFlight) && !status.LastRequestAt.Add(statusLifetime).After(now) {
			// A crash can leave both files; the durable marker takes precedence.
			if err := writeJSON(filepath.Dir(s.ledgerPath), s.retiredPath(name), true); err != nil {
				return err
			}
			if err := os.Remove(path); err != nil {
				return err
			}
		} else if recover && status.InFlight {
			status.InFlight, status.State = false, usageUnknown
			if err := s.writeStatus(path, status); err != nil {
				return err
			}
		}
	}
	return nil
}

func (b *broker) prune() {
	if b.forge != nil {
		b.forge.prune()
	}
	s := &b.spending
	s.mu.Lock()
	defer s.mu.Unlock()
	now := b.now()
	if !now.Before(s.nextPrune) {
		s.nextPrune = now.Add(time.Hour)
		if s.cleanStatuses(now, false) != nil {
			s.failed = true
		}
	}
}

func (s *brokerSpending) saveLedger() error {
	if err := writeJSON(filepath.Dir(s.ledgerPath), s.ledgerPath, s.host); err != nil {
		s.failed = true
		return err
	}
	return nil
}

type modelCharge struct {
	id     uint64
	path   string
	status allowanceStatus
}

func (b *broker) admit(g runGrant, units int64) (modelCharge, string) {
	s := &b.spending
	s.mu.Lock()
	defer s.mu.Unlock()
	charge := modelCharge{path: filepath.Join(s.statusDir, g.Allowance+".json")}
	if s.failed {
		return charge, usageUnknown
	}
	if _, err := os.Lstat(s.retiredPath(filepath.Base(charge.path))); err == nil {
		return charge, allowanceRetired
	} else if !errors.Is(err, os.ErrNotExist) {
		return charge, usageUnknown
	}
	now := b.now().UTC()
	status, err := s.readStatus(charge.path)
	limit := min(g.Limit, b.config.MaxRunTokens)
	if errors.Is(err, os.ErrNotExist) {
		status = allowanceStatus{Schema: schema, Limit: limit}
	} else if err != nil || status.InFlight || status.State == usageUnknown {
		return charge, usageUnknown
	} else {
		status.Limit = min(status.Limit, limit)
	}
	status.LastRequestAt = now
	if status.units() >= status.Limit*20 {
		status.State = limitReached
		if s.writeStatus(charge.path, status) != nil {
			return charge, usageUnknown
		}
		return charge, "budget_exhausted"
	}
	remaining := b.config.HostCapTokens * 20
	for id, entry := range s.host.Ledger {
		if !entry.Until.After(now) {
			delete(s.host.Ledger, id)
		} else {
			remaining = max(0, remaining-entry.Units)
		}
	}
	if units > remaining || len(s.host.Ledger) == maxHostEntries || s.host.Next == ^uint64(0) {
		status.State = hostCapReached
		if s.writeStatus(charge.path, status) != nil {
			return charge, usageUnknown
		}
		return charge, hostCapReached
	}
	// The crash window between these two writes can lose budget but cannot buy a request.
	s.host.Next++
	charge.id = s.host.Next
	s.host.Ledger[charge.id] = hostReservation{units, now.Add(modelTimeout + hostWindow)}
	if s.saveLedger() != nil {
		return charge, usageUnknown
	}
	status.State, status.InFlight = active, true
	status.RequestCount++
	charge.status = status
	if s.writeStatus(charge.path, status) != nil {
		return charge, usageUnknown
	}
	return charge, ""
}

func (b *broker) settle(charge modelCharge, usage *modelUsage) bool {
	s := &b.spending
	s.mu.Lock()
	defer s.mu.Unlock()
	status := charge.status
	status.InFlight, status.State = false, usageUnknown
	if usage != nil && usage.valid() {
		status.modelUsage.Input += usage.Input
		status.modelUsage.CacheCreation += usage.CacheCreation
		status.modelUsage.CacheRead += usage.CacheRead
		status.modelUsage.Output += usage.Output
		if status.modelUsage.valid() && s.replaceReservation(charge.id, usage.units(), b.now().UTC()) == nil {
			status.WeightedTotal = float64(status.units()) / 20
			status.State = active
			if status.units() >= status.Limit*20 {
				status.State = limitReached
			}
		} else {
			status.modelUsage = charge.status.modelUsage
		}
	}
	return s.writeStatus(charge.path, status) == nil && status.State != usageUnknown
}

func (s *brokerSpending) replaceReservation(id uint64, units int64, now time.Time) error {
	if units == 0 {
		delete(s.host.Ledger, id)
	} else {
		s.host.Ledger[id] = hostReservation{units, now.Add(hostWindow)}
	}
	return s.saveLedger()
}

type allowanceQueue struct {
	refs int
	turn chan struct{}
}

func (b *broker) enter(ctx context.Context, allowance string) (func(), bool) {
	b.queueMu.Lock()
	q := b.queues[allowance]
	if q == nil {
		q = &allowanceQueue{turn: make(chan struct{}, 1)}
		b.queues[allowance] = q
	}
	q.refs++
	b.queueMu.Unlock()
	leave := func() {
		b.queueMu.Lock()
		defer b.queueMu.Unlock()
		q.refs--
		if q.refs == 0 {
			delete(b.queues, allowance)
		}
	}
	timer := time.NewTimer(b.wait)
	defer timer.Stop()
	select {
	case q.turn <- struct{}{}:
		return func() { <-q.turn; leave() }, true
	case <-timer.C:
	case <-ctx.Done():
	}
	leave()
	return nil, false
}
