package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	ownerDeviceRoute  = "/v1/owner/device"
	ownerDeviceAdmin  = "/v1/owner/device/admin"
	ownerRegistryFile = "registry.json"
	ownerDeviceLimit  = 64
	ownerDeviceTTL    = 10 * time.Minute
)

type ownerDevicesConfig struct {
	Socket       string `json:"socket"`
	AdminSocket  string `json:"admin_socket"`
	StateDir     string `json:"state_dir"`
	Build        string `json:"build"`
	ViewerOrigin string `json:"viewer_origin"`
}

type ownerRegistry struct {
	Host      string          `json:"host"`
	Keys      []string        `json:"keys"`
	Candidate *ownerCandidate `json:"candidate,omitempty"`
}

type ownerCandidate struct {
	Key     string    `json:"key"`
	Expires time.Time `json:"expires"`
}

type ownerChallenge struct {
	Challenge string `json:"challenge"`
	expires   time.Time
}

type ownerPair struct{ key, signer string }

type ownerDevices struct {
	mu        sync.Mutex
	registry  ownerRegistry
	path      string
	config    ownerDevicesConfig
	heartbeat func() *brokerHeartbeat
	failed    bool
	now       func() time.Time
	bootstrap ownerChallenge
	code      []byte
	attempts  int
	pending   map[string]ownerChallenge
	removals  map[ownerPair]ownerChallenge
	approvals map[string]ownerApprovalChallenge
	forge     *forgeBroker
}

func openOwnerDevices(ctx context.Context, c ownerDevicesConfig, inbox string, shared []string, heartbeat func() *brokerHeartbeat, now func() time.Time, forge *forgeBroker) (func(), error) {
	if !mandateIsolated(heartbeat().Isolation) {
		return nil, errors.New("owner devices require container or separate_user isolation")
	}
	c.Socket, c.AdminSocket, c.StateDir = filepath.Clean(c.Socket), filepath.Clean(c.AdminSocket), filepath.Clean(c.StateDir)
	carrierDir := filepath.Dir(c.Socket)
	if !filepath.IsAbs(c.Socket) || !filepath.IsAbs(c.StateDir) || filepath.Dir(c.AdminSocket) != c.StateDir ||
		filepath.Base(c.AdminSocket) == ownerRegistryFile || filepath.Base(c.AdminSocket) == ownerAdmissionFile ||
		strings.HasPrefix(filepath.Base(c.AdminSocket), ownerMandatePrefix) || !brokerOwnedDir(carrierDir, 0022) {
		return nil, errors.New("owner devices require absolute paths, a protected carrier directory and an admin socket inside state_dir")
	}
	statePath, err := resolveInbox(c.StateDir)
	carrierPath, carrierErr := resolveInbox(carrierDir)
	if err != nil || carrierErr != nil || pathInside(inbox, carrierPath) || pathInside(inbox, carrierDir) {
		return nil, errors.New("keep owner device sockets outside the inbox")
	}
	for _, dir := range shared {
		resolved, err := resolveInbox(dir)
		if err != nil || pathInside(resolved, statePath) || pathInside(statePath, resolved) ||
			pathInside(dir, c.StateDir) || pathInside(c.StateDir, dir) {
			return nil, errors.New("keep owner device state_dir separate from shared directories")
		}
	}
	if err := os.Mkdir(statePath, 0700); err == nil {
		parent, err := os.Open(filepath.Dir(statePath))
		if err != nil {
			return nil, errors.New("cannot open owner device state_dir parent")
		}
		err = parent.Sync()
		parent.Close()
		if err != nil {
			return nil, errors.New("cannot sync owner device state_dir parent")
		}
	} else if !errors.Is(err, os.ErrExist) {
		return nil, errors.New("cannot create owner device state_dir")
	}
	if info, err := os.Lstat(c.StateDir); err != nil || info.Mode().Perm() != 0700 || !brokerOwnedDir(c.StateDir, 0077) {
		return nil, errors.New("owner device state_dir must be a gateway-owned directory with mode 0700")
	}
	lock, err := os.Open(statePath)
	if err != nil {
		return nil, errors.New("cannot open owner device state_dir")
	}
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		lock.Close()
		return nil, errors.New("cannot take exclusive owner device state lock")
	}
	d := &ownerDevices{path: filepath.Join(statePath, ownerRegistryFile), now: now, config: c, heartbeat: heartbeat, forge: forge,
		pending: make(map[string]ownerChallenge), removals: make(map[ownerPair]ownerChallenge),
		approvals: make(map[string]ownerApprovalChallenge)}
	if err := d.load(); err != nil {
		lock.Close()
		return nil, err
	}
	carrier, err := listenBrokerSocket(filepath.Join(carrierPath, filepath.Base(c.Socket)), 0660)
	if err != nil {
		lock.Close()
		return nil, err
	}
	admin, err := listenBrokerSocket(filepath.Join(statePath, filepath.Base(c.AdminSocket)), 0600)
	if err != nil {
		carrier.Close()
		lock.Close()
		return nil, err
	}
	publicServer := brokerServer(ctx, d.handler(ownerDeviceRoute))
	adminServer := brokerServer(ctx, d.handler(ownerDeviceAdmin))
	d.forge = forge
	if forge != nil {
		forge.owners.Store(d)
	}
	go publicServer.Serve(carrier)
	go adminServer.Serve(admin)
	return func() {
		carrier.Close()
		admin.Close()
		publicServer.Close()
		adminServer.Close()
		// Drain in-flight handlers before releasing the registry lock.
		d.mu.Lock()
		d.failed = true
		d.mu.Unlock()
		lock.Close()
	}, nil
}

func (d *ownerDevices) load() error {
	err := readBrokerJSON(d.path, &d.registry)
	if errors.Is(err, os.ErrNotExist) {
		if d.save(ownerRegistry{Host: ownerRandom(32), Keys: []string{}}) {
			return nil
		}
		return errors.New("cannot create owner device registry")
	}
	r := d.registry
	if err != nil || ownerDecode(r.Host, 32) == nil || r.Keys == nil || len(r.Keys) > ownerDeviceLimit {
		return errors.New("invalid owner device registry")
	}
	for i, key := range r.Keys {
		if ownerPublicKey(key) == nil || i > 0 && r.Keys[i-1] >= key {
			return errors.New("invalid owner device registry key")
		}
	}
	if r.Candidate != nil && (ownerPublicKey(r.Candidate.Key) == nil || r.Candidate.Expires.IsZero() || slices.Contains(r.Keys, r.Candidate.Key)) {
		return errors.New("invalid owner device registry candidate")
	}
	return nil
}

func (d *ownerDevices) save(next ownerRegistry) bool {
	if err := writeJSON(filepath.Dir(d.path), d.path, next); err != nil {
		// Directory sync can fail after rename; do not serve either version.
		d.failed = true
		return false
	}
	d.registry = next
	return true
}

func ownerRandom(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func ownerDecode(encoded string, size int) []byte {
	if len(encoded) != base64.RawURLEncoding.EncodedLen(size) {
		return nil
	}
	b, err := base64.RawURLEncoding.Strict().DecodeString(encoded)
	if err != nil || len(b) != size {
		return nil
	}
	return b
}

func ownerPublicKey(key string) *ecdsa.PublicKey {
	curve := elliptic.P256()
	x, y := elliptic.Unmarshal(curve, ownerDecode(key, 65))
	if x == nil {
		return nil
	}
	return &ecdsa.PublicKey{Curve: curve, X: x, Y: y}
}

func ownerDeviceMessage(action, host, challenge, key string) []byte {
	return []byte(strings.Join([]string{"niwa-owner-device-v1", action, host, challenge, key}, "\n"))
}

func (d *ownerDevices) verifies(req ownerDeviceRequest, c ownerChallenge, now time.Time) bool {
	if c.Challenge != req.Challenge || !c.expires.After(now) || !slices.Contains(d.registry.Keys, req.Signer) {
		return false
	}
	return verifyOwnerSignature(req.Signer, req.Proof, ownerDeviceMessage(req.Action, d.registry.Host, req.Challenge, req.Key))
}

func verifyOwnerSignature(signer, proof string, message []byte) bool {
	key, sig := ownerPublicKey(signer), ownerDecode(proof, 64)
	if key == nil || sig == nil {
		return false
	}
	digest := sha256.Sum256(message)
	return ecdsa.Verify(key, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:]))
}

type ownerDeviceRequest struct {
	Action, Key, Signer, Challenge, Proof, Fingerprint string
	Payload                                            json.RawMessage
}

type ownerDeviceError struct {
	status        int
	kind, message string
}

var (
	ownerInvalid          = &ownerDeviceError{400, "invalid_request_error", "invalid owner device request"}
	ownerBootstrapRefused = &ownerDeviceError{403, "bootstrap_refused", "bootstrap refused; request a fresh code on the server shell"}
	ownerProofRefused     = &ownerDeviceError{403, "device_proof_refused", "owner device proof refused; refresh device state"}
	ownerDeviceConflict   = &ownerDeviceError{409, "device_conflict", "key is already active or awaiting shell activation"}
	ownerLimit            = &ownerDeviceError{429, "device_limit", "owner device limit reached; remove an old device or wait for pending requests to expire"}
	ownerUnavailable      = &ownerDeviceError{503, "owner_devices_unavailable", "owner device registry unavailable"}
)

func (d *ownerDevices) activate(key string) *ownerDeviceError {
	if len(d.registry.Keys) == ownerDeviceLimit {
		return ownerLimit
	}
	next := d.registry
	if next.Candidate != nil && next.Candidate.Key == key {
		next.Candidate = nil
	}
	next.Keys = append(slices.Clone(next.Keys), key)
	slices.Sort(next.Keys)
	if !d.save(next) {
		return ownerUnavailable
	}
	delete(d.pending, key)
	return nil
}

func (d *ownerDevices) remove(i int) *ownerDeviceError {
	next := d.registry
	key := next.Keys[i]
	next.Keys = slices.Delete(slices.Clone(next.Keys), i, i+1)
	if !d.save(next) {
		return ownerUnavailable
	}
	for pair := range d.removals {
		if pair.key == key || pair.signer == key {
			delete(d.removals, pair)
		}
	}
	if len(next.Keys) == 0 {
		clear(d.pending)
	}
	return nil
}

func (d *ownerDevices) handler(route string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.RequestURI != route {
			modelError(w, 403, "permission_error", "owner device route not allowed")
			return
		}
		var req ownerDeviceRequest
		if readBoundedJSON(r.Body, 12<<10, &req) != nil {
			modelError(w, ownerInvalid.status, ownerInvalid.kind, ownerInvalid.message)
			return
		}
		d.mu.Lock()
		var response any
		var failure *ownerDeviceError
		switch {
		case d.failed:
			failure = ownerUnavailable
		case route == ownerDeviceAdmin:
			response, failure = d.admin(req, d.now())
		default:
			response, failure = d.carrier(req, d.now())
		}
		d.mu.Unlock()
		if failure != nil {
			modelError(w, failure.status, failure.kind, failure.message)
			return
		}
		if response == nil {
			response = struct{}{}
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		json.NewEncoder(w).Encode(response)
	}
}

func (d *ownerDevices) bootstrapDevice(req ownerDeviceRequest) *ownerDeviceError {
	if len(d.code) == 0 {
		return ownerBootstrapRefused
	}
	code := d.code
	d.attempts++
	if d.attempts == 5 {
		d.code = nil
	}
	mac := hmac.New(sha256.New, code)
	mac.Write(ownerDeviceMessage("bootstrap", d.registry.Host, req.Challenge, req.Key))
	if !hmac.Equal(mac.Sum(nil), ownerDecode(req.Proof, sha256.Size)) || req.Challenge != d.bootstrap.Challenge || ownerPublicKey(req.Key) == nil || slices.Contains(d.registry.Keys, req.Key) {
		return ownerBootstrapRefused
	}
	d.code = nil
	next := d.registry
	next.Candidate = &ownerCandidate{Key: req.Key, Expires: d.bootstrap.expires}
	if !d.save(next) {
		return ownerUnavailable
	}
	delete(d.pending, req.Key)
	return nil
}

func (d *ownerDevices) carrier(req ownerDeviceRequest, now time.Time) (any, *ownerDeviceError) {
	if !d.bootstrap.expires.After(now) {
		d.code = nil
	}
	for key, c := range d.pending {
		if !c.expires.After(now) {
			delete(d.pending, key)
		}
	}
	switch req.Action {
	case "state":
		type device struct {
			Key       string `json:"key"`
			Challenge string `json:"challenge,omitempty"`
		}
		state := struct {
			Host      string   `json:"host"`
			Devices   []device `json:"devices"`
			Pending   []device `json:"pending"`
			Bootstrap string   `json:"bootstrap,omitempty"`
		}{Host: d.registry.Host, Devices: []device{}, Pending: []device{}}
		for _, key := range d.registry.Keys {
			state.Devices = append(state.Devices, device{Key: key})
		}
		for key, c := range d.pending {
			state.Pending = append(state.Pending, device{Key: key, Challenge: c.Challenge})
		}
		slices.SortFunc(state.Pending, func(a, b device) int { return strings.Compare(a.Key, b.Key) })
		if len(d.code) != 0 {
			state.Bootstrap = d.bootstrap.Challenge
		}
		return state, nil
	case "bootstrap":
		return nil, d.bootstrapDevice(req)
	case "prepare-sign":
		return d.prepareApproval(req.Payload, now)
	case "submit-sign":
		return nil, d.submitApproval(req, now)
	case "mandate-support":
		var payload map[string]json.RawMessage
		if len(req.Payload) != 0 && (json.Unmarshal(req.Payload, &payload) != nil || payload == nil || len(payload) != 0) {
			return nil, ownerInvalid
		}
		return nil, d.mandateSupport()
	case "mandate-status", "mandate-pause", "mandate-resume", "mandate-revoke":
		return d.mandateAction(req, now)
	case "request":
		if len(d.registry.Keys) == 0 {
			return nil, &ownerDeviceError{403, "no_enrolled_device", "no active owner device; use the server shell"}
		}
		if ownerPublicKey(req.Key) == nil {
			return nil, ownerInvalid
		}
		if candidate := d.registry.Candidate; (candidate != nil && candidate.Key == req.Key && candidate.Expires.After(now)) || slices.Contains(d.registry.Keys, req.Key) {
			return nil, ownerDeviceConflict
		}
		if _, ok := d.pending[req.Key]; !ok {
			if len(d.pending) == ownerDeviceLimit {
				return nil, ownerLimit
			}
			d.pending[req.Key] = ownerChallenge{ownerRandom(32), now.Add(ownerDeviceTTL)}
		}
		return nil, nil
	case "add":
		if !d.verifies(req, d.pending[req.Key], now) {
			return nil, ownerProofRefused
		}
		return nil, d.activate(req.Key)
	case "prepare-remove", "remove":
		i, found := slices.BinarySearch(d.registry.Keys, req.Key)
		if !found || req.Key == req.Signer || !slices.Contains(d.registry.Keys, req.Signer) {
			return nil, ownerProofRefused
		}
		pair := ownerPair{req.Key, req.Signer}
		c := d.removals[pair]
		if req.Action == "prepare-remove" {
			if !c.expires.After(now) {
				c = ownerChallenge{ownerRandom(32), now.Add(ownerDeviceTTL)}
				d.removals[pair] = c
			}
			return c, nil
		}
		if !d.verifies(req, c, now) {
			return nil, ownerProofRefused
		}
		return nil, d.remove(i)
	default:
		return nil, ownerInvalid
	}
}
