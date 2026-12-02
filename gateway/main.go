package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

type config struct {
	Inbox        string         `json:"inbox"`
	StateDir     string         `json:"state_dir"`
	PollInterval string         `json:"poll_interval"`
	Sources      []sourceConfig `json:"sources"`
	Broker       *brokerConfig  `json:"broker"`
}

var repoName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$`)

func validRepository(repo string) bool {
	return repoName.MatchString(repo) && !strings.HasSuffix(repo, "/.") && !strings.HasSuffix(repo, "/..")
}

func readConfig(path string) (config, time.Duration, error) {
	var c config
	f, err := os.Open(path)
	if err != nil {
		return c, 0, errors.New("cannot open config file")
	}
	defer f.Close()
	dec := json.NewDecoder(f)
	dec.DisallowUnknownFields()
	const replacement = `replace top-level repositories and token_file with "sources": [{"name": "github", "kind": "github", "token_file": "/absolute/token", "repositories": ["owner/repo"]}]`
	if err := dec.Decode(&c); err != nil {
		switch strings.ToLower(err.Error()) {
		case `json: unknown field "repositories"`, `json: unknown field "token_file"`:
			return c, 0, errors.New(replacement)
		}
		return c, 0, errors.New("invalid gateway config JSON")
	}
	if dec.Decode(new(any)) != io.EOF {
		return c, 0, errors.New("invalid gateway config JSON")
	}
	interval, err := time.ParseDuration(c.PollInterval)
	if err != nil || interval <= 0 {
		return c, 0, errors.New("poll_interval must be a positive duration such as 30s")
	}
	if !filepath.IsAbs(c.Inbox) || len(c.Sources) == 0 {
		return c, 0, errors.New("provide an absolute inbox path and at least one source; " + replacement)
	}
	seen := make(map[string]bool)
	for i := range c.Sources {
		src := &c.Sources[i]
		if err := src.validate(); err != nil {
			return c, 0, err
		}
		if seen[src.Name] {
			return c, 0, errors.New("source names must be distinct")
		}
		seen[src.Name] = true
	}
	return c, interval, nil
}

func resolveInbox(path string) (string, error) {
	resolved, err := filepath.EvalSymlinks(path)
	if !errors.Is(err, os.ErrNotExist) {
		return resolved, err
	}
	// The inbox need not exist yet, but an existing parent can be an alias.
	parent := filepath.Dir(path)
	if parent == path {
		return "", err
	}
	resolved, err = resolveInbox(parent)
	return filepath.Join(resolved, filepath.Base(path)), err
}

func pathInside(dir, path string) bool {
	rel, err := filepath.Rel(dir, path)
	return err == nil && filepath.IsLocal(rel)
}

// defaultStateDir keeps private state beside the inbox, never inside the host-writable maildir.
func defaultStateDir(inbox string) string {
	return filepath.Join(filepath.Dir(inbox), "gateway-state")
}

// resolvePaths returns the resolved inbox and private state directory.
func resolvePaths(c config) (string, string, error) {
	inbox, err := resolveInbox(c.Inbox)
	if err != nil {
		return "", "", errors.New("cannot resolve inbox path")
	}
	state := c.StateDir
	if state == "" {
		state = defaultStateDir(c.Inbox)
	}
	if !filepath.IsAbs(state) {
		return "", "", errors.New("state_dir must be an absolute path")
	}
	resolved, err := resolveInbox(state)
	if err != nil || pathInside(inbox, resolved) || pathInside(resolved, inbox) || pathInside(c.Inbox, state) {
		return "", "", errors.New("state_dir must be outside the inbox, including symlink aliases")
	}
	return inbox, resolved, nil
}

func readToken(path string) (string, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return "", errors.New("cannot open token file")
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return "", errors.New("token file must be a regular file")
	}
	if info.Mode().Perm()&0077 != 0 {
		return "", errors.New("token file must not grant group or other permissions; use chmod 600")
	}
	data, err := io.ReadAll(io.LimitReader(f, 4097))
	token := strings.TrimSpace(string(data))
	if err != nil || len(data) > 4096 || token == "" {
		return "", errors.New("cannot read a nonempty token from token file")
	}
	return token, nil
}

func pollingToken(configuredInbox, inbox, path string) (string, error) {
	tokenPath, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", errors.New("cannot resolve token file path")
	}
	tokenParent, err := filepath.EvalSymlinks(filepath.Dir(path))
	if err != nil {
		return "", errors.New("cannot resolve token file directory")
	}
	if pathInside(configuredInbox, path) || pathInside(inbox, tokenPath) || pathInside(inbox, tokenParent) {
		return "", errors.New("token_file must be outside the inbox, including symlink aliases")
	}
	return readToken(tokenPath)
}

func openGateway(path string, makeSource func(sourceConfig, string) source, now func() time.Time, testMode bool) (*gateway, error) {
	c, interval, err := readConfig(path)
	if err != nil {
		return nil, err
	}
	inbox, state, err := resolvePaths(c)
	if err != nil {
		return nil, err
	}
	if _, err := os.Lstat(legacyStateDir(inbox)); !errors.Is(err, os.ErrNotExist) {
		return nil, errors.New("inbox/.gateway holds legacy private state; stop the gateway and run niwa-gateway -config PATH -migrate-state")
	}
	g := &gateway{
		inbox: inbox, state: state, configuredInbox: c.Inbox, interval: interval, now: now,
		heartbeat: heartbeat{
			Version: "0.1.0", SupportedSchemas: []int{schema}, StartedAt: now().UTC(),
			PollInterval: interval.String(), Sources: make(map[string]sourceStatus), Repositories: make(map[string]repoStatus),
		},
	}
	var tokens []string
	for _, cfg := range c.Sources {
		token, err := pollingToken(c.Inbox, inbox, cfg.TokenFile)
		if err != nil {
			return nil, err
		}
		tokens = append(tokens, token)
		g.credentials = append(g.credentials, jsonStringContents(token))
		var poller source
		if makeSource != nil {
			poller = makeSource(cfg, token)
		} else if !testMode && cfg.Kind == "github" {
			gh := newGitHub(token, now)
			gh.http = cfg.client
			poller = gh
		} else if !testMode && cfg.Kind == "gitlab" {
			poller = newGitLab(cfg, token, len(g.credentials)-1, now)
		}
		if poller != nil {
			if poller.Name() != cfg.Name {
				return nil, errors.New("poll source does not match configured instance")
			}
			g.sources = append(g.sources, pollInstance{cfg, poller})
		}
		g.heartbeat.Sources[cfg.Name] = sourceStatus{sourceIdentity: cfg.sourceIdentity}
		for _, repo := range cfg.Repositories {
			status := repoStatus{}
			if poller == nil && !testMode {
				status.LastError = "polling is not implemented for this source kind"
			}
			g.heartbeat.Repositories[repositoryKey(cfg.Name, repo)] = status
		}
	}
	if g.containsCredential(g.heartbeat) {
		return nil, errors.New("gateway configuration contains credential material")
	}
	for _, dir := range []string{filepath.Join(inbox, "tmp"), filepath.Join(inbox, "new"), filepath.Join(inbox, "cur"), state} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			return nil, errors.New("cannot create inbox directories")
		}
	}
	if c.Broker != nil {
		c.Broker.sources = c.Sources
		g.broker, err = openBroker(*c.Broker, inbox, state, testMode, now)
		if err != nil {
			return nil, err
		}
		for _, key := range g.broker.keys {
			g.credentials = append(g.credentials, jsonStringContents(key))
		}
		if g.broker.forge != nil {
			for _, token := range g.broker.forge.tokens() {
				g.credentials = append(g.credentials, jsonStringContents(token))
			}
		}
		for _, token := range tokens {
			if g.broker.holdsCredential(token) {
				g.broker.close()
				return nil, errors.New("polling and broker credentials must be distinct")
			}
		}
		if g.containsCredential(g.broker.heartbeat()) || g.containsCredential(g.heartbeat) {
			g.broker.close()
			return nil, errors.New("gateway configuration contains credential material")
		}
	}
	return g, nil
}

func jsonStringContents(value string) []byte {
	encoded, _ := json.Marshal(value)
	return encoded[1 : len(encoded)-1]
}

func main() {
	flags := flag.NewFlagSet("niwa-gateway", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "", "path to the gateway JSON config")
	testMode := flags.Bool("test-mode", false, "allow a loopback broker upstream for hermetic tests")
	deviceAction := flags.String("owner-devices", "", "code, list, activate, or remove owner devices")
	deviceSocket := flags.String("owner-device-socket", "", "path to the owner device admin Unix socket")
	fingerprint := flags.String("fingerprint", "", "owner device fingerprint for activate or remove")
	migrate := flags.Bool("migrate-state", false, "move legacy inbox/.gateway state to state_dir, then exit")
	const usage = "usage: niwa-gateway -config PATH [-test-mode | -migrate-state] or -owner-devices code|list|activate|remove -owner-device-socket PATH [-fingerprint FP]"
	err := flags.Parse(os.Args[1:])
	if errors.Is(err, flag.ErrHelp) {
		log.Print(usage)
		return
	}
	if err != nil || flags.NArg() != 0 {
		log.Fatal(usage)
	}
	if *deviceAction != "" && *configPath == "" && !*testMode {
		if err := ownerDeviceCLI(os.Stdout, *deviceAction, *deviceSocket, *fingerprint); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *configPath == "" || *deviceAction != "" || *deviceSocket != "" || *fingerprint != "" {
		log.Fatal(usage)
	}
	if *migrate {
		if *testMode {
			log.Fatal(usage)
		}
		if err := migrateState(*configPath); err != nil {
			log.Fatal(err)
		}
		return
	}
	g, err := openGateway(*configPath, nil, time.Now, *testMode)
	if err != nil {
		log.Fatal(err)
	}
	if g.broker != nil {
		defer g.broker.close()
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	for ctx.Err() == nil {
		if err := g.cycle(ctx); err != nil {
			if g.broker != nil {
				g.broker.close()
			}
			log.Fatal(err)
		}
		select {
		case <-ctx.Done():
		case <-time.After(g.interval):
		}
	}
}
