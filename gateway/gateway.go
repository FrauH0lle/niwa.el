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
	"unicode/utf8"
)

type source interface {
	// Name identifies this instance in published entries and on disk.
	Name() string
	ValidRepository(repo string) bool
	// An error discards the batch; PartialError reports an independently failed scan.
	Poll(ctx context.Context, repo, checkpoint string) (Batch, error)
}

type managedPollSource interface {
	refreshCredential(*gateway, string)
	pollStatus() sourceStatus
}

var errPollNotFound = errors.New("source object unavailable")

// Only source-owned, static diagnostics may appear in the heartbeat.
type pollStatus string

func (s pollStatus) Error() string { return string(s) }

type Batch struct {
	Observations  []Observation
	Checkpoint    string
	RateRemaining *int
	PartialError  error
}

type pollInstance struct {
	config sourceConfig
	source source
}

type gateway struct {
	inbox           string
	state           string
	configuredInbox string
	interval        time.Duration
	sources         []pollInstance
	now             func() time.Time
	credentials     [][]byte
	heartbeat       heartbeat
	broker          *broker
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
	Key        string        `json:"key"`
	ObjectKind string        `json:"object_kind"`
	ObjectID   string        `json:"object_id"`
	Version    objectVersion `json:"version"`
	Entry      entry         `json:"entry"`
}

type publishedEvent struct {
	Source     string   `json:"source,omitempty"` // the GitLab instance; absent for github, whose evidence predates it
	Repository string   `json:"repo"`
	Thread     string   `json:"thread"`
	Head       string   `json:"head,omitempty"`
	Kinds      []string `json:"kinds"`
	Author     int64    `json:"author"`
}

func publishedEventName(id string) string { return "event-" + id + ".json" }

func objectKey(source, repo, kind, id string) string {
	return digest([4]string{source, repo, kind, id})
}

func validObjectIdentity(kind, id string) bool {
	return kind != "" && id != "" && len(kind) <= 1024 && len(id) <= 1024 &&
		utf8.ValidString(kind) && utf8.ValidString(id)
}

func (v objectVersion) id(key string) string {
	return digest([]any{key, v.Counter, v.Hash})
}

type pendingBatch struct {
	Repo       string        `json:"repo"`
	Checkpoint *string       `json:"checkpoint"`
	Changes    []publication `json:"changes"`
}

type stagedBatch struct {
	pendingBatch
	Source  string `json:"source,omitempty"`
	BaseURL string `json:"base_url,omitempty"`
}

func (p stagedBatch) instance() string {
	if p.Source == "" {
		return defaultSourceName
	}
	return p.Source
}

func checkpointKey(instance, repo string) string {
	if instance == defaultSourceName {
		return repo
	}
	return repositoryKey(instance, repo)
}

func repositoryKey(instance, repo string) string {
	return instance + ":" + repo
}

func digest(v any) string {
	data, _ := json.Marshal(v)
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func validDigest(s string) bool {
	if len(s) != 2*sha256.Size {
		return false
	}
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

func (g *gateway) readLedger() (ledger, error) {
	var stored struct {
		Objects          map[string]objectVersion `json:"objects"`
		CommittedThrough *time.Time               `json:"committed_through"`
	}
	err := readState(g.statePath("ledger.json"), &stored)
	if errors.Is(err, os.ErrNotExist) {
		return ledger{Objects: make(map[string]objectVersion)}, nil
	}
	invalid := errors.New("cannot read publication ledger")
	if err != nil || stored.Objects == nil || stored.CommittedThrough == nil ||
		(len(stored.Objects) == 0) != stored.CommittedThrough.IsZero() {
		return ledger{}, invalid
	}
	for key, v := range stored.Objects {
		if !validDigest(key) || v.Counter == 0 || !validDigest(v.Hash) {
			return ledger{}, invalid
		}
	}
	return ledger{stored.Objects, *stored.CommittedThrough}, nil
}

func (g *gateway) cycle(ctx context.Context) error {
	l, err := g.readLedger()
	if err == nil && len(g.sources) != 0 {
		err = g.scan(ctx, &l)
	}
	if !l.CommittedThrough.IsZero() {
		g.heartbeat.CommittedThrough = &l.CommittedThrough
	}
	// Group-readable so a separate gateway user can share the inbox with the host through a group.
	tmp, mode := filepath.Join(g.inbox, "tmp"), os.FileMode(0640)
	if g.broker != nil {
		g.broker.prune()
		g.heartbeat.Broker = g.broker.heartbeat()
		tmp = g.inbox
	}
	if g.containsCredential(g.heartbeat) {
		return errors.Join(err, errors.New("gateway heartbeat contains credential material"))
	}
	if writeJSONMode(tmp, filepath.Join(g.inbox, "gateway.json"), g.heartbeat, mode) != nil {
		return errors.Join(err, errors.New("cannot write gateway heartbeat"))
	}
	return err
}

func (g *gateway) scan(ctx context.Context, l *ledger) error {
	for _, instance := range g.sources {
		if s, ok := instance.source.(managedPollSource); ok {
			s.refreshCredential(g, instance.config.TokenFile)
		}
	}
	checkpoints := make(map[string]*string)
	if err := readState(g.statePath("checkpoints.json"), &checkpoints); err != nil && !errors.Is(err, os.ErrNotExist) || checkpoints == nil {
		return errors.New("cannot read scan checkpoints")
	}
	var pending stagedBatch
	if err := readState(g.statePath("pending.json"), &pending); err == nil {
		if err := g.validatePending(l, pending); err != nil {
			return err
		}
		if err := g.finishBatch(l, checkpoints, pending); err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	for _, instance := range g.sources {
		if err := g.scanInstance(ctx, l, checkpoints, instance); err != nil {
			return err
		}
		if s, ok := instance.source.(managedPollSource); ok {
			g.heartbeat.Sources[instance.config.Name] = s.pollStatus()
		}
	}
	return nil
}

func (g *gateway) scanInstance(ctx context.Context, l *ledger, checkpoints map[string]*string, active pollInstance) error {
	instance := active.config.Name
	for _, repo := range active.config.Repositories {
		if ctx.Err() != nil {
			return nil
		}
		statusKey := repositoryKey(instance, repo)
		status := g.heartbeat.Repositories[statusKey]
		key := checkpointKey(instance, repo)
		var checkpoint string
		if saved, exists := checkpoints[key]; exists {
			if saved == nil {
				status.LastError = "invalid repository checkpoint"
				g.heartbeat.Repositories[statusKey] = status
				continue
			}
			checkpoint = *saved
		}
		batch, err := active.source.Poll(ctx, repo, checkpoint)
		if batch.RateRemaining != nil {
			rate := *batch.RateRemaining
			status.RateRemaining = &rate
		}
		status.LastError = ""
		if err != nil {
			status.LastError = repositoryPollError(err)
			g.heartbeat.Repositories[statusKey] = status
			continue
		}
		changes, err := g.prepare(instance, repo, batch, l)
		if err != nil {
			status.LastError = err.Error()
			g.heartbeat.Repositories[statusKey] = status
			continue
		}
		if len(changes) > 0 {
			pending := stagedBatch{pendingBatch: pendingBatch{repo, &batch.Checkpoint, changes}}
			if instance != defaultSourceName {
				pending.Source, pending.BaseURL = instance, active.config.BaseURL
			}
			if writeJSON(g.statePath(""), g.statePath("pending.json"), pending) != nil {
				err = errors.New("cannot stage inbox entries for crash replay")
			} else {
				err = g.finishBatch(l, checkpoints, pending)
			}
		} else {
			err = g.commitCheckpoint(checkpoints, key, batch.Checkpoint)
		}
		if err != nil {
			status.LastError = err.Error()
			g.heartbeat.Repositories[statusKey] = status
			return err
		}
		if batch.PartialError != nil {
			status.LastError = repositoryPollError(batch.PartialError)
		} else {
			success := g.now().UTC()
			status.LastSuccess = &success
		}
		g.heartbeat.Repositories[statusKey] = status
	}
	return nil
}

func repositoryPollError(err error) string {
	if errors.Is(err, errPollNotFound) {
		return "repository unavailable: no access or gone"
	}
	if safe, ok := err.(pollStatus); ok {
		return safe.Error()
	}
	return "repository poll failed"
}

func (g *gateway) statePath(name string) string {
	return filepath.Join(g.state, name)
}

func (g *gateway) containsCredential(value any) bool {
	data, _ := json.Marshal(value)
	for _, credential := range g.credentials {
		if bytes.Contains(data, credential) {
			return true
		}
	}
	return false
}

func (g *gateway) prepare(instance, repo string, batch Batch, l *ledger) ([]publication, error) {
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
		if g.containsCredential(ob) || g.containsCredential([2]string{ob.ObjectKind, ob.ObjectID}) {
			return nil, errors.New("source observation contains credential material")
		}
		key := objectKey(instance, repo, ob.ObjectKind, ob.ObjectID)
		if seen[key] || !validObjectIdentity(ob.ObjectKind, ob.ObjectID) {
			return nil, errors.New("invalid or duplicate source object")
		}
		seen[key] = true
		hash := ob.changeHash()
		prior := l.Objects[key]
		if prior.Hash == hash {
			continue
		}
		if ob.ObjectKind == "comment" && ob.Author != nil && prior.Counter > 0 {
			// A changed comment is an edit even when the timestamps agree.
			author := *ob.Author
			author.Edited = true
			ob.Author = &author
		}
		version := objectVersion{prior.Counter + 1, hash}
		if version.Counter == 0 {
			return nil, errors.New("publication counter exhausted")
		}
		ob.Snapshot = ob.Snapshot.bounded()
		if ob.Mentions == nil {
			ob.Mentions = []string{}
		}
		e := entry{schema, version.id(key), instance, repo, now, ob}
		if err := e.checkLimits(); err != nil {
			return nil, err
		}
		changes = append(changes, publication{key, ob.ObjectKind, ob.ObjectID, version, e})
	}
	return changes, nil
}

func (g *gateway) validatePending(l *ledger, pending stagedBatch) error {
	invalid := errors.New("invalid staged publication batch")
	instance := pending.instance()
	var matched bool
	for _, active := range g.sources {
		if active.config.Name == instance && active.source.ValidRepository(pending.Repo) {
			matched = pending.BaseURL == active.config.BaseURL ||
				instance == defaultSourceName && pending.BaseURL == ""
			break
		}
	}
	if !matched || len(pending.Changes) == 0 ||
		pending.Checkpoint == nil || g.containsCredential(*pending.Checkpoint) {
		return invalid
	}
	first := pending.Changes[0].Entry
	if first.PublishedAt.IsZero() || first.PublishedAt.Before(l.CommittedThrough) {
		return invalid
	}
	seen := make(map[string]bool)
	for _, change := range pending.Changes {
		e, v := change.Entry, change.Version
		if e.Schema != schema || e.Source != instance || e.Repo != pending.Repo || !e.PublishedAt.Equal(first.PublishedAt) ||
			!validObjectIdentity(change.ObjectKind, change.ObjectID) || change.Key != objectKey(e.Source, e.Repo, change.ObjectKind, change.ObjectID) ||
			seen[change.Key] || v.Counter == 0 || !validDigest(v.Hash) || e.ID != v.id(change.Key) ||
			e.checkLimits() != nil || g.containsCredential(change) {
			return invalid
		}
		seen[change.Key] = true
		prior := l.Objects[change.Key]
		if first.PublishedAt.Equal(l.CommittedThrough) {
			if prior != v {
				return invalid
			}
		} else if v.Counter != prior.Counter+1 || v.Hash == prior.Hash {
			return invalid
		}
	}
	return nil
}

func (g *gateway) finishBatch(l *ledger, checkpoints map[string]*string, pending stagedBatch) error {
	// Retain the exact batch until both commits finish, even if a consumer claims it.
	if at := pending.Changes[0].Entry.PublishedAt; at.After(l.CommittedThrough) {
		for _, change := range pending.Changes {
			e := change.Entry
			if err := writeJSONMode(filepath.Join(g.inbox, "tmp"), filepath.Join(g.inbox, "new", e.ID+".json"), e, 0640); err != nil {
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
	// Evidence names its instance: account IDs on one forge instance never authenticate another's.
	source := pending.instance()
	if source == defaultSourceName {
		source = ""
	}
	for _, change := range pending.Changes {
		e := change.Entry
		if e.Author != nil && e.Author.ID > 0 {
			facts := publishedEvent{source, e.Repo, e.Thread, e.Snapshot.HeadSHA, e.Kinds, e.Author.ID}
			if err := writeJSON(g.statePath(""), g.statePath(publishedEventName(e.ID)), facts); err != nil {
				return errors.New("cannot commit inbox event evidence")
			}
		}
	}
	if err := g.commitCheckpoint(checkpoints, checkpointKey(pending.instance(), pending.Repo), *pending.Checkpoint); err != nil {
		return err
	}
	if err := os.Remove(g.statePath("pending.json")); err != nil {
		return errors.New("cannot clear committed publication batch")
	}
	return nil
}

func (g *gateway) commitCheckpoint(checkpoints map[string]*string, key, checkpoint string) error {
	if saved := checkpoints[key]; saved == nil || *saved != checkpoint {
		checkpoints[key] = &checkpoint
		if writeJSON(g.statePath(""), g.statePath("checkpoints.json"), checkpoints) != nil {
			return errors.New("cannot commit scan checkpoints")
		}
	}
	return nil
}

func readState(path string, dest any) error {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		// A dangling link is existing state, not permission to start fresh.
		if _, statErr := os.Lstat(path); errors.Is(statErr, os.ErrNotExist) {
			return os.ErrNotExist
		}
	}
	if err != nil || json.Unmarshal(data, dest) != nil {
		return errors.New("cannot read gateway state")
	}
	return nil
}

func writeJSON(tmp, path string, value any) error {
	return writeJSONMode(tmp, path, value, 0600)
}

func writeJSONMode(tmp, path string, value any, mode os.FileMode) error {
	f, err := os.CreateTemp(tmp, ".write-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err := f.Chmod(mode); err != nil {
		f.Close()
		return err
	}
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
