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

const defaultSourceName = "github"

type config struct {
	Inbox        string        `json:"inbox"`
	PollInterval string        `json:"poll_interval"`
	Repositories []string      `json:"repositories"`
	TokenFile    string        `json:"token_file"`
	Broker       *brokerConfig `json:"broker"`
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
	if dec.Decode(&c) != nil || dec.Decode(new(any)) != io.EOF {
		return c, 0, errors.New("invalid gateway config JSON")
	}
	interval, err := time.ParseDuration(c.PollInterval)
	if err != nil || interval <= 0 {
		return c, 0, errors.New("poll_interval must be a positive duration such as 30s")
	}
	if !filepath.IsAbs(c.Inbox) || !filepath.IsAbs(c.TokenFile) || len(c.Repositories) == 0 {
		return c, 0, errors.New("provide absolute inbox and token_file paths and at least one repository")
	}
	seen := make(map[string]bool)
	for _, repo := range c.Repositories {
		key := strings.ToLower(repo)
		if !validRepository(repo) || seen[key] {
			return c, 0, errors.New("repositories must be distinct OWNER/NAME pairs")
		}
		seen[key] = true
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

func openGateway(path string, makeSource func(string) source, now func() time.Time, testMode bool) (*gateway, error) {
	c, interval, err := readConfig(path)
	if err != nil {
		return nil, err
	}
	inbox, err := resolveInbox(c.Inbox)
	if err != nil {
		return nil, errors.New("cannot resolve inbox path")
	}
	tokenPath, err := filepath.EvalSymlinks(c.TokenFile)
	if err != nil {
		return nil, errors.New("cannot resolve token file path")
	}
	tokenParent, err := filepath.EvalSymlinks(filepath.Dir(c.TokenFile))
	if err != nil {
		return nil, errors.New("cannot resolve token file directory")
	}
	if pathInside(c.Inbox, c.TokenFile) || pathInside(inbox, tokenPath) || pathInside(inbox, tokenParent) {
		return nil, errors.New("token_file must be outside the inbox, including symlink aliases")
	}
	token, err := readToken(tokenPath)
	if err != nil {
		return nil, err
	}
	g := &gateway{
		inbox: inbox, repos: c.Repositories, interval: interval, now: now,
		heartbeat: heartbeat{
			Version: "0.1.0", SupportedSchemas: []int{schema}, StartedAt: now().UTC(),
			PollInterval: interval.String(), Repositories: make(map[string]repoStatus),
		},
	}
	g.credentials = [][]byte{jsonStringContents(token)}
	if g.containsCredential(c.Repositories) {
		return nil, errors.New("repository configuration contains credential material")
	}
	for _, repo := range c.Repositories {
		g.heartbeat.Repositories[repo] = repoStatus{}
	}
	for _, dir := range []string{"tmp", "new", "cur", ".gateway"} {
		if err := os.MkdirAll(filepath.Join(inbox, dir), 0700); err != nil {
			return nil, errors.New("cannot create inbox directories")
		}
	}
	if c.Broker != nil {
		g.broker, err = openBroker(*c.Broker, inbox, testMode, now)
		if err != nil {
			return nil, err
		}
		for _, key := range g.broker.keys {
			g.credentials = append(g.credentials, jsonStringContents(key))
		}
		sharedToken := g.broker.isModelKey(token)
		if g.broker.forge != nil {
			pat := g.broker.forge.pat
			g.credentials = append(g.credentials, jsonStringContents(pat))
			sharedToken = sharedToken || pat == token
		}
		if sharedToken || g.containsCredential(g.broker.heartbeat()) || g.containsCredential(c.Repositories) {
			g.broker.close()
			return nil, errors.New("gateway configuration contains credential material")
		}
	}
	if makeSource != nil {
		g.source = makeSource(token)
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
	const usage = "usage: niwa-gateway -config PATH [-test-mode] or -owner-devices code|list|activate|remove -owner-device-socket PATH [-fingerprint FP]"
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
	makeSource := func(token string) source { return newGitHub(token, time.Now) }
	if *testMode {
		makeSource = nil
	}
	g, err := openGateway(*configPath, makeSource, time.Now, *testMode)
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
