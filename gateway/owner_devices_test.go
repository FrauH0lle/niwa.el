package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func deviceFixture(t *testing.T) (brokerConfig, string) {
	t.Helper()
	c, inbox := brokerFixture(t, http.NotFound)
	root := filepath.Dir(inbox)
	dir := filepath.Join(root, "owner-private")
	c.OwnerDevices = &ownerDevicesConfig{Socket: filepath.Join(root, "socket", "owner.sock"), AdminSocket: filepath.Join(dir, "admin.sock"), StateDir: dir}
	return c, inbox
}

func deviceCall(t *testing.T, client *http.Client, route, body string, status int, out any) {
	t.Helper()
	r, err := client.Post("http://broker"+route, "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer r.Body.Close()
	data, err := io.ReadAll(r.Body)
	if err != nil || r.StatusCode != status {
		t.Fatalf("%s %s: %d %s, %v; want %d", route, body, r.StatusCode, data, err, status)
	}
	if out != nil {
		if err := json.Unmarshal(data, out); err != nil {
			t.Fatal(err)
		}
	} else if status == 200 && strings.TrimSpace(string(data)) != "{}" {
		t.Fatalf("nonempty mutation response %s", data)
	}
}

type deviceWireState struct {
	Host, Bootstrap string
	Devices         []struct{ Key string }
	Pending         []struct{ Key, Challenge string }
}

func deviceState(t *testing.T, carrier *http.Client) deviceWireState {
	t.Helper()
	var state deviceWireState
	deviceCall(t, carrier, "/v1/owner/device", `{"action":"state"}`, 200, &state)
	return state
}

func deviceKey(t *testing.T) (*ecdsa.PrivateKey, string, string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	raw := elliptic.Marshal(key.Curve, key.X, key.Y)
	digest := sha256.Sum256(raw)
	hexDigest := strings.ToUpper(hex.EncodeToString(digest[:16]))
	var groups []string
	for i := 0; i < len(hexDigest); i += 4 {
		groups = append(groups, hexDigest[i:i+4])
	}
	return key, base64.RawURLEncoding.EncodeToString(raw), strings.Join(groups, "-")
}

func devicePacket(action, key, signer, challenge, proof string) string {
	b, _ := json.Marshal(map[string]string{"action": action, "key": key, "signer": signer, "challenge": challenge, "proof": proof})
	return string(b)
}

func deviceCode(t *testing.T, admin *http.Client) []byte {
	t.Helper()
	var result struct{ Code string }
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"code"}`, 200, &result)
	// This decoder is independent of the gateway encoder.
	prefix := strings.Fields("ash blue bright clay cloud dawn dusk fern frost gold green grey oak red snow white")
	suffix := strings.Fields("bank bell bird brook cliff field fish hill leaf moon peak pine reed rock shore stone")
	words := strings.Split(result.Code, " ")
	if len(words) != 16 {
		t.Fatal("expected 16 code words")
	}
	var code []byte
	for _, word := range words {
		for i, a := range prefix {
			for j, b := range suffix {
				if word == a+b {
					code = append(code, byte(16*i+j))
				}
			}
		}
	}
	if len(code) != 16 {
		t.Fatal("invalid code words")
	}
	return code
}

func bootstrapPacket(code []byte, host, challenge, key string) string {
	mac := hmac.New(sha256.New, code)
	io.WriteString(mac, "niwa-owner-device-v1\nbootstrap\n"+host+"\n"+challenge+"\n"+key)
	return devicePacket("bootstrap", key, "", challenge, base64.RawURLEncoding.EncodeToString(mac.Sum(nil)))
}

func TestOwnerDeviceBootstrapAndAdminBoundary(t *testing.T) {
	c, inbox := deviceFixture(t)
	b, model := startTestBroker(t, c, inbox, time.Now)
	d := c.OwnerDevices
	carrier, admin := brokerClient(t, d.Socket), brokerClient(t, d.AdminSocket)
	for path, perm := range map[string]os.FileMode{d.Socket: 0660, d.AdminSocket: 0600, d.StateDir: 0700} {
		if info, err := os.Lstat(path); err != nil || info.Mode().Perm() != perm {
			t.Fatalf("incorrect permissions for %s: %v, %v", path, info, err)
		}
	}
	deviceCall(t, carrier, "/v1/owner/device/admin", `{"action":"code"}`, 403, nil)
	deviceCall(t, carrier, "/v1/owner/device", `{"action":"code"}`, 400, nil)
	deviceCall(t, admin, "/v1/owner/device", `{"action":"state"}`, 403, nil)
	deviceCall(t, model, "/v1/owner/device", `{"action":"state"}`, 403, nil)
	_, key, fingerprint := deviceKey(t)
	deviceCall(t, carrier, "/v1/owner/device", devicePacket("request", key, "", "", ""), 403, nil)
	code := deviceCode(t, admin)
	state := deviceState(t, carrier)
	for _, value := range []string{state.Host, state.Bootstrap} {
		raw, err := base64.RawURLEncoding.Strict().DecodeString(value)
		if err != nil || len(raw) != 32 {
			t.Fatalf("not a 32-byte base64url value: %q", value)
		}
	}
	proof := bootstrapPacket(code, state.Host, state.Bootstrap, key)
	_, substitute, wrongFingerprint := deviceKey(t)
	deviceCall(t, carrier, "/v1/owner/device", strings.Replace(proof, key, substitute, 1), 403, nil)
	deviceCall(t, carrier, "/v1/owner/device", proof, 200, nil)
	deviceCall(t, carrier, "/v1/owner/device", proof, 403, nil)
	if s := deviceState(t, carrier); s.Host != state.Host || s.Bootstrap != "" || len(s.Devices) != 0 || len(s.Pending) != 0 {
		t.Fatalf("carrier leaked inactive bootstrap candidate: %+v", s)
	}
	deviceCall(t, carrier, "/v1/owner/device", devicePacket("request", substitute, "", "", ""), 403, nil)
	var listing struct {
		Active  []string
		Pending string
	}
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"list"}`, 200, &listing)
	if listing.Pending != fingerprint || len(listing.Active) != 0 {
		t.Fatalf("unexpected admin list %+v", listing)
	}
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+wrongFingerprint+`"}`, 403, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+fingerprint+`"}`, 200, nil)
	b.close()
	startTestBroker(t, c, inbox, time.Now)
	if s := deviceState(t, carrier); s.Host != state.Host || len(s.Devices) != 1 || s.Devices[0].Key != key {
		t.Fatalf("active key/host not durable: %+v", s)
	}
}

func deviceSign(t *testing.T, signer *ecdsa.PrivateKey, action, host, challenge, key string) string {
	t.Helper()
	message := []byte("niwa-owner-device-v1\n" + action + "\n" + host + "\n" + challenge + "\n" + key)
	digest := sha256.Sum256(message)
	r, s, err := ecdsa.Sign(rand.Reader, signer, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return base64.RawURLEncoding.EncodeToString(sig)
}

func TestOwnerDevicePairingAndSignedRemoval(t *testing.T) {
	var offset atomic.Int64
	c, inbox := deviceFixture(t)
	startTestBroker(t, c, inbox, func() time.Time { return time.Unix(offset.Load(), 0) })
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	post := func(body string, status int, out any) {
		t.Helper()
		deviceCall(t, carrier, "/v1/owner/device", body, status, out)
	}
	firstPriv, firstKey, firstFP := deviceKey(t)
	secondPriv, secondKey, secondFP := deviceKey(t)
	_, thirdKey, _ := deviceKey(t)
	code := deviceCode(t, admin)
	state := deviceState(t, carrier)
	post(bootstrapPacket(code, state.Host, state.Bootstrap, firstKey), 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+firstFP+`"}`, 200, nil)
	request := devicePacket("request", secondKey, "", "", "")
	post(request, 200, nil)
	pending := deviceState(t, carrier).Pending
	if len(pending) != 1 || pending[0].Key != secondKey || pending[0].Challenge == "" {
		t.Fatalf("expected advertised second-device challenge, got %+v", pending)
	}
	post(request, 200, nil)
	challenge := pending[0].Challenge
	if deviceState(t, carrier).Pending[0].Challenge != challenge {
		t.Fatal("live pending challenge changed")
	}
	proof := deviceSign(t, firstPriv, "add", state.Host, challenge, secondKey)
	post(devicePacket("add", thirdKey, firstKey, challenge, proof), 403, nil)
	post(devicePacket("add", secondKey, secondKey, challenge, deviceSign(t, secondPriv, "add", state.Host, challenge, secondKey)), 403, nil)
	offset.Add(600)
	post(devicePacket("add", secondKey, firstKey, challenge, proof), 403, nil)
	post(request, 200, nil)
	challenge = deviceState(t, carrier).Pending[0].Challenge
	proof = deviceSign(t, firstPriv, "add", state.Host, challenge, secondKey)
	post(devicePacket("add", secondKey, firstKey, challenge, proof), 200, nil)
	if s := deviceState(t, carrier); len(s.Devices) != 2 || len(s.Pending) != 0 {
		t.Fatalf("second key not active: %+v", s)
	}
	post(devicePacket("prepare-remove", firstKey, firstKey, "", ""), 403, nil)
	var prepared struct{ Challenge string }
	post(devicePacket("prepare-remove", secondKey, firstKey, "", ""), 200, &prepared)
	proof = deviceSign(t, firstPriv, "remove", state.Host, prepared.Challenge, secondKey)
	removal := devicePacket("remove", secondKey, firstKey, prepared.Challenge, proof)
	post(devicePacket("remove", firstKey, secondKey, prepared.Challenge, proof), 403, nil)
	post(removal, 200, nil)
	post(removal, 403, nil)
	if s := deviceState(t, carrier); len(s.Devices) != 1 || s.Devices[0].Key != firstKey {
		t.Fatalf("removed key still active: %+v", s)
	}
	post(devicePacket("request", thirdKey, "", "", ""), 200, nil)
	challenge = deviceState(t, carrier).Pending[0].Challenge
	post(devicePacket("add", thirdKey, secondKey, challenge, deviceSign(t, secondPriv, "add", state.Host, challenge, thirdKey)), 403, nil)
	// Shell recovery must retain existing device keys and old proofs must not come back to life.
	code = deviceCode(t, admin)
	state = deviceState(t, carrier)
	post(bootstrapPacket(code, state.Host, state.Bootstrap, secondKey), 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+secondFP+`"}`, 200, nil)
	post(devicePacket("prepare-remove", secondKey, firstKey, "", ""), 200, &prepared)
	post(removal, 403, nil)
	if len(deviceState(t, carrier).Devices) != 2 {
		t.Fatal("shell recovery replaced existing device key")
	}
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"remove","fingerprint":"`+secondFP+`"}`, 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"remove","fingerprint":"`+firstFP+`"}`, 200, nil)
	if s := deviceState(t, carrier); len(s.Devices) != 0 || len(s.Pending) != 0 {
		t.Fatalf("admin did not clear active and stale pending state: %+v", s)
	}
}

func TestOwnerDeviceBootstrapExpiryAttemptsAndConcurrency(t *testing.T) {
	var offset atomic.Int64
	now := func() time.Time { return time.Unix(offset.Load(), 0) }
	c, inbox := deviceFixture(t)
	b, _ := startTestBroker(t, c, inbox, now)
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	_, key, fp := deviceKey(t)
	newProof := func() string {
		code := deviceCode(t, admin)
		s := deviceState(t, carrier)
		return bootstrapPacket(code, s.Host, s.Bootstrap, key)
	}
	const route = "/v1/owner/device"
	proof := newProof()
	offset.Add(600)
	deviceCall(t, carrier, route, proof, 403, nil)
	proof = newProof()
	for i := 0; i < 5; i++ {
		deviceCall(t, carrier, route, devicePacket("bootstrap", "wrong", "", "", ""), 403, nil)
	}
	deviceCall(t, carrier, route, proof, 403, nil)
	if deviceState(t, carrier).Bootstrap != "" {
		t.Fatal("spent challenge still advertised")
	}
	proof = newProof()
	const contenders = 8
	start := make(chan struct{})
	results := make(chan int, contenders)
	for i := 0; i < contenders; i++ {
		go func() {
			<-start
			r, err := carrier.Post("http://broker"+route, "application/json", strings.NewReader(proof))
			if err != nil {
				results <- 0
				return
			}
			io.Copy(io.Discard, r.Body)
			r.Body.Close()
			results <- r.StatusCode
		}()
	}
	close(start)
	var successes int
	for i := 0; i < contenders; i++ {
		switch s := <-results; s {
		case 200:
			successes++
		case 403:
		default:
			t.Errorf("unexpected concurrent status %d", s)
		}
	}
	if successes != 1 {
		t.Fatalf("bootstrap succeeded %d times, want one", successes)
	}
	b.close()
	startTestBroker(t, c, inbox, now)
	var list struct{ Pending string }
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"list"}`, 200, &list)
	if list.Pending != fp || len(deviceState(t, carrier).Devices) != 0 {
		t.Fatal("candidate did not stay inactive after restart")
	}
	offset.Add(600)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+fp+`"}`, 403, nil)
}

func TestOwnerDeviceRefusesSharedAdminAndCorruptRegistry(t *testing.T) {
	c, inbox := deviceFixture(t)
	d := c.OwnerDevices
	openErr := func() {
		t.Helper()
		if b, err := openBroker(c, inbox, defaultStateDir(inbox), true, time.Now); err == nil {
			b.close()
			t.Fatal("gateway started with unsafe owner device setup")
		}
	}
	good := *d
	d.AdminSocket = filepath.Join(filepath.Dir(d.Socket), "admin.sock")
	openErr()
	*d = good
	rootAlias := filepath.Join(filepath.Dir(inbox), "alias")
	if err := os.Symlink(inbox, rootAlias); err != nil {
		t.Fatal(err)
	}
	d.StateDir = filepath.Join(rootAlias, "owner-private")
	d.AdminSocket = filepath.Join(d.StateDir, "admin.sock")
	openErr()
	if _, err := os.Stat(filepath.Join(inbox, "owner-private")); !os.IsNotExist(err) {
		t.Fatalf("owner device state touched inbox: %v", err)
	}
	*d = good
	if err := os.Mkdir(d.StateDir, 0750); err != nil {
		t.Fatal(err)
	}
	openErr()
	if err := os.Chmod(d.StateDir, 0700); err != nil {
		t.Fatal(err)
	}
	c.Isolation = "same_user"
	openErr()
	c.Isolation = "container"
	registry := filepath.Join(d.StateDir, "registry.json")
	const corrupt = `{"host":"not-a-host-id","keys":[]}`
	if err := os.WriteFile(registry, []byte(corrupt), 0600); err != nil {
		t.Fatal(err)
	}
	openErr()
	if data, err := os.ReadFile(registry); err != nil || string(data) != corrupt {
		t.Fatalf("corrupt registry was not preserved: %q, %v", data, err)
	}
}

func TestOwnerDeviceWriteFailureStopsRegistryService(t *testing.T) {
	c, inbox := deviceFixture(t)
	b, _ := startTestBroker(t, c, inbox, time.Now)
	d := c.OwnerDevices
	carrier, admin := brokerClient(t, d.Socket), brokerClient(t, d.AdminSocket)
	_, key, fp := deviceKey(t)
	code := deviceCode(t, admin)
	s := deviceState(t, carrier)
	deviceCall(t, carrier, "/v1/owner/device", bootstrapPacket(code, s.Host, s.Bootstrap, key), 200, nil)
	path := filepath.Join(d.StateDir, "registry.json")
	if err := os.Rename(path, path+".backup"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	const adminRoute = "/v1/owner/device/admin"
	deviceCall(t, admin, adminRoute, `{"action":"activate","fingerprint":"`+fp+`"}`, 503, nil)
	var failure struct{ Error struct{ Type string } }
	deviceCall(t, carrier, "/v1/owner/device", `{"action":"state"}`, 503, &failure)
	if failure.Error.Type != "owner_devices_unavailable" {
		t.Fatalf("unexpected write failure envelope: %+v", failure)
	}
	b.close()
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path+".backup", path); err != nil {
		t.Fatal(err)
	}
	startTestBroker(t, c, inbox, time.Now)
	if s := deviceState(t, carrier); len(s.Devices) != 0 {
		t.Fatalf("failed activation became active on restart: %+v", s)
	}
}
