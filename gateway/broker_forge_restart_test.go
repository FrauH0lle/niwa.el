package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// The fixture is a may_have_sent pr_update intent written by the broker before the forge adapter seam.
func TestForgePendingIntentFromBeforeAdapterSeamResolves(t *testing.T) {
	body, op := forgeTestOperation(t)
	fixture, err := os.ReadFile(filepath.Join("testdata", "pre-forge-adapter", op.ledgerName()))
	if err != nil {
		t.Fatal(err)
	}
	var golden forgeReceipt
	if err := json.Unmarshal(forgeGolden(t, "forge-receipt"), &golden); err != nil {
		t.Fatal(err)
	}
	unknown := golden
	unknown.Outcome = forgeUnknown
	other := "Someone else's body"
	for _, tc := range []struct {
		name   string
		text   forgeText
		entry  []byte
		status int
		want   forgeReceipt
	}{
		{"approved text observed", op.Approved, fixture, 200, golden},
		{"unrelated text stays unknown", forgeText{Title: "Other", Body: &other}, fixture, 200, unknown},
		{"tampered entry is refused", op.Approved, bytes.Replace(fixture, []byte("may_have_sent"), []byte("bogus"), 1), 503, forgeReceipt{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var gets int
			c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet || r.URL.RequestURI() != "/repos/owner/project/pulls/42" {
					t.Errorf("reconciliation sent %s %s", r.Method, r.URL)
					return
				}
				gets++
				forgeTestPR(w, tc.text, op.Head, op.Branch)
			})
			if err := os.WriteFile(filepath.Join(defaultStateDir(inbox), op.ledgerName()), tc.entry, 0600); err != nil {
				t.Fatal(err)
			}
			startTestBroker(t, c, inbox, forgeClock)
			r, _ := http.NewRequest(http.MethodPost, "http://forge"+forgeReceiptRoute, bytes.NewReader(body))
			r.Header.Set("X-Niwa-Run", fakeNonce)
			response, err := brokerClient(t, c.Forge.Socket).Do(r)
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			data, _ := io.ReadAll(response.Body)
			var got forgeReceipt
			if response.StatusCode != tc.status || (tc.status == 200 && (json.Unmarshal(data, &got) != nil || !reflect.DeepEqual(got, tc.want))) {
				t.Fatalf("HTTP %d: %s", response.StatusCode, data)
			}
			if tc.status == 200 && gets != 1 {
				t.Fatalf("reconciliation made %d reads", gets)
			}
		})
	}
}
