package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestStartupRefusesTokenInSharedInbox(t *testing.T) {
	for _, alias := range []string{"direct", "token symlink", "inbox symlink", "outbound symlink"} {
		t.Run(alias, func(t *testing.T) {
			inbox, outside, path := testConfig(t, testRepo)
			if err := os.Mkdir(inbox, 0700); err != nil {
				t.Fatal(err)
			}
			inside := filepath.Join(inbox, "token")
			if alias == "outbound symlink" {
				if err := os.Symlink(outside, inside); err != nil {
					t.Fatal(err)
				}
			} else {
				writeFixture(t, inside, []byte(testToken), 0600)
			}
			tokenPath, inboxPath := inside, inbox
			if alias == "token symlink" || alias == "inbox symlink" {
				link := filepath.Join(filepath.Dir(inbox), "alias")
				target := inside
				if alias == "inbox symlink" {
					target = inbox
					inboxPath = link
				} else {
					tokenPath = link
				}
				if err := os.Symlink(target, link); err != nil {
					t.Fatal(err)
				}
			}
			data, err := json.Marshal(config{Inbox: inboxPath, PollInterval: "30s", Sources: githubTestConfig(tokenPath, testRepo)})
			if err != nil {
				t.Fatal(err)
			}
			writeFixture(t, path, data, 0600)
			opened := false
			_, err = openGateway(path, func(sourceConfig, string) source {
				opened = true
				return nil
			}, time.Now, false)
			if opened || err == nil || !strings.Contains(err.Error(), "outside the inbox") || strings.Contains(err.Error(), testToken) {
				t.Fatalf("token path was not refused safely: source opened=%v, error=%v", opened, err)
			}
			if _, err := os.Stat(filepath.Join(inbox, "new")); !os.IsNotExist(err) {
				t.Fatal("unsafe startup created inbox state")
			}
		})
	}
}
