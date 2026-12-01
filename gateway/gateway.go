package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"time"
)

type source interface {
	// An incomplete poll returns an error, even if it obtained partial results.
	Poll(ctx context.Context, repo, checkpoint string) (Batch, error)
}

type Batch struct {
	Observations  []Observation
	Checkpoint    string
	RateRemaining *int
}

type gateway struct {
	inbox      string
	repos      []string
	interval   time.Duration
	source     source
	now        func() time.Time
	credential []byte
	heartbeat  heartbeat
}

type objectVersion struct {
	Counter uint64 `json:"counter"`
	Hash    string `json:"hash"`
}

type ledger struct {
	Objects          map[string]objectVersion `json:"objects"`
	CommittedThrough time.Time                `json:"committed_through"`
}

type publication struct {
	Key     string        `json:"key"`
	Version objectVersion `json:"version"`
	Entry   entry         `json:"entry"`
}

func digest(v any) string {
	data, _ := json.Marshal(v)
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func (g *gateway) cycle(ctx context.Context) error {
	l := ledger{Objects: make(map[string]objectVersion)}
	err := g.scan(ctx, &l)
	if !l.CommittedThrough.IsZero() {
		g.heartbeat.CommittedThrough = &l.CommittedThrough
	}
	if writeJSON(filepath.Join(g.inbox, "tmp"), filepath.Join(g.inbox, "gateway.json"), g.heartbeat) != nil {
		return errors.Join(err, errors.New("cannot write gateway heartbeat"))
	}
	return err
}

func (g *gateway) scan(ctx context.Context, l *ledger) error {
	if err := readState(g.statePath("ledger.json"), l); err != nil || l.Objects == nil {
		return errors.New("cannot read publication ledger")
	}
	var pending []publication
	if err := readState(g.statePath("pending.json"), &pending); err != nil {
		return err
	}
	if err := g.publish(l, pending); err != nil {
		return err
	}
	checkpoints := make(map[string]string)
	if err := readState(g.statePath("checkpoints.json"), &checkpoints); err != nil || checkpoints == nil {
		return errors.New("cannot read scan checkpoints")
	}
	failed := false
	for _, repo := range g.repos {
		if ctx.Err() != nil {
			return nil
		}
		batch, err := g.source.Poll(ctx, repo, checkpoints[repo])
		status := g.heartbeat.Repositories[repo]
		if batch.RateRemaining != nil {
			rate := *batch.RateRemaining
			status.RateRemaining = &rate
		}
		status.LastError = ""
		if err != nil {
			status.LastError = "repository poll failed"
			if errors.Is(err, errSourceUnavailable) {
				status.LastError = "repository source not configured in this build"
			}
			g.heartbeat.Repositories[repo] = status
			failed = true
			continue
		}
		changes, err := g.prepare(repo, batch, l)
		if err != nil {
			status.LastError = err.Error()
			g.heartbeat.Repositories[repo] = status
			failed = true
			continue
		}
		if len(changes) > 0 {
			if writeJSON(g.statePath(""), g.statePath("pending.json"), changes) != nil {
				err = errors.New("cannot stage inbox entries for crash replay")
			} else {
				err = g.publish(l, changes)
			}
			if err != nil {
				status.LastError = err.Error()
				g.heartbeat.Repositories[repo] = status
				return err
			}
		}
		checkpoints[repo] = batch.Checkpoint
		success := g.now().UTC()
		status.LastSuccess = &success
		g.heartbeat.Repositories[repo] = status
	}
	if failed || ctx.Err() != nil {
		return nil
	}
	if err := writeJSON(g.statePath(""), g.statePath("checkpoints.json"), checkpoints); err != nil {
		return errors.New("cannot commit scan checkpoints")
	}
	return nil
}

func (g *gateway) statePath(name string) string {
	return filepath.Join(g.inbox, ".gateway", name)
}

func (g *gateway) containsCredential(value any) bool {
	data, _ := json.Marshal(value)
	return bytes.Contains(data, g.credential)
}

func (g *gateway) prepare(repo string, batch Batch, l *ledger) ([]publication, error) {
	var changes []publication
	seen := make(map[string]bool)
	now := g.now().UTC()
	if !now.After(l.CommittedThrough) {
		now = l.CommittedThrough.Add(time.Nanosecond)
	}
	if g.containsCredential(batch.Checkpoint) {
		return nil, errors.New("source checkpoint contains credential material")
	}
	for _, ob := range batch.Observations {
		if g.containsCredential(ob) {
			return nil, errors.New("source observation contains credential material")
		}
		key := digest([4]string{"github", repo, ob.ObjectKind, ob.ObjectID})
		if seen[key] || ob.ObjectKind == "" || ob.ObjectID == "" {
			return nil, errors.New("invalid or duplicate source object")
		}
		seen[key] = true
		hash := ob.Snapshot.changeHash()
		prior := l.Objects[key]
		if prior.Hash == hash {
			continue
		}
		version := objectVersion{prior.Counter + 1, hash}
		id := digest([]any{key, version.Counter, hash})
		ob.Snapshot = ob.Snapshot.bounded()
		if ob.Mentions == nil {
			ob.Mentions = []string{}
		}
		changes = append(changes, publication{key, version, entry{schema, id, "github", repo, now, ob}})
	}
	return changes, nil
}

func (g *gateway) publish(l *ledger, pending []publication) error {
	if len(pending) == 0 {
		return nil
	}
	// Retain the exact batch until the ledger commits, even if a consumer claims it.
	if at := pending[0].Entry.PublishedAt; at.After(l.CommittedThrough) {
		for _, change := range pending {
			e := change.Entry
			if err := writeJSON(filepath.Join(g.inbox, "tmp"), filepath.Join(g.inbox, "new", e.ID+".json"), e); err != nil {
				return errors.New("cannot publish inbox entry")
			}
			l.Objects[change.Key] = change.Version
		}
		next := ledger{l.Objects, at}
		if err := writeJSON(g.statePath(""), g.statePath("ledger.json"), next); err != nil {
			return errors.New("cannot commit publication ledger")
		}
		l.CommittedThrough = at
	}
	if err := os.Remove(g.statePath("pending.json")); err != nil {
		return errors.New("cannot clear committed publication batch")
	}
	return nil
}

func readState(path string, dest any) error {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil || json.Unmarshal(data, dest) != nil {
		return errors.New("cannot read gateway state")
	}
	return nil
}

func writeJSON(tmp, path string, value any) error {
	f, err := os.CreateTemp(tmp, ".write-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	err = enc.Encode(value)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err := os.Rename(f.Name(), path); err != nil {
		return err
	}
	dir, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}
