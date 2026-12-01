package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"time"
)

func ownerWords(code []byte) string {
	prefix := strings.Fields("ash blue bright clay cloud dawn dusk fern frost gold green grey oak red snow white")
	suffix := strings.Fields("bank bell bird brook cliff field fish hill leaf moon peak pine reed rock shore stone")
	words := make([]string, len(code))
	for i, b := range code {
		words[i] = prefix[b>>4] + suffix[b&15]
	}
	return strings.Join(words, " ")
}

func ownerFingerprint(key string) string {
	digest := sha256.Sum256(ownerDecode(key, 65))
	encoded := strings.ToUpper(hex.EncodeToString(digest[:16]))
	groups := make([]string, 8)
	for i := range groups {
		groups[i] = encoded[i*4 : i*4+4]
	}
	return strings.Join(groups, "-")
}

type ownerAdminReply struct {
	Code    string   `json:"code,omitempty"`
	Active  []string `json:"active,omitempty"`
	Pending string   `json:"pending,omitempty"`
}

func (d *ownerDevices) admin(req ownerDeviceRequest, now time.Time) (any, *ownerDeviceError) {
	candidate := d.registry.Candidate
	liveCandidate := candidate != nil && candidate.Expires.After(now)
	switch req.Action {
	case "code":
		if candidate != nil {
			next := d.registry
			next.Candidate = nil
			if !d.save(next) {
				return nil, ownerUnavailable
			}
		}
		d.code = make([]byte, 16)
		rand.Read(d.code)
		d.bootstrap = ownerChallenge{ownerRandom(32), now.Add(ownerDeviceTTL)}
		d.attempts = 0
		return ownerAdminReply{Code: ownerWords(d.code)}, nil
	case "list":
		result := ownerAdminReply{}
		for _, key := range d.registry.Keys {
			result.Active = append(result.Active, ownerFingerprint(key))
		}
		if liveCandidate {
			result.Pending = ownerFingerprint(candidate.Key)
		}
		return result, nil
	case "activate":
		if liveCandidate && req.Fingerprint == ownerFingerprint(candidate.Key) {
			return nil, d.activate(candidate.Key)
		}
		return nil, &ownerDeviceError{403, "device_proof_refused", "no live bootstrap key with the supplied fingerprint"}
	case "remove":
		for i, key := range d.registry.Keys {
			if req.Fingerprint == ownerFingerprint(key) {
				return nil, d.remove(i)
			}
		}
		return nil, &ownerDeviceError{403, "device_proof_refused", "no active device with the supplied fingerprint"}
	default:
		return nil, ownerInvalid
	}
}

func ownerDeviceCLI(out io.Writer, action, socket, fingerprint string) error {
	switch action {
	case "code", "list", "activate", "remove":
	default:
		return errors.New("owner-devices must be code, list, activate, or remove")
	}
	needsFingerprint := action == "activate" || action == "remove"
	if !filepath.IsAbs(socket) || needsFingerprint != (fingerprint != "") {
		return errors.New("provide an absolute -owner-device-socket and -fingerprint for activate or remove only")
	}
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	body, _ := json.Marshal(map[string]string{"action": action, "fingerprint": fingerprint})
	resp, err := client.Post("http://broker"+ownerDeviceAdmin, "application/json", strings.NewReader(string(body)))
	if err != nil {
		return errors.New("cannot reach owner device admin socket")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("owner device admin command refused (HTTP %d); check the admin socket and live fingerprints", resp.StatusCode)
	}
	var result ownerAdminReply
	if readBoundedJSON(resp.Body, 16<<10, &result) != nil || action == "code" && result.Code == "" {
		return errors.New("invalid owner device admin response")
	}
	if action == "code" {
		_, err := fmt.Fprintln(out, result.Code)
		return err
	}
	for _, key := range result.Active {
		if _, err := fmt.Fprintln(out, "active", key); err != nil {
			return err
		}
	}
	if result.Pending != "" {
		_, err := fmt.Fprintln(out, "pending", result.Pending)
		return err
	}
	return nil
}
