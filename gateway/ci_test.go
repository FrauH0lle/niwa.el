package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestCIRequiresRestrictedACPStreamToPass(t *testing.T) {
	workflow, err := os.ReadFile("../.github/workflows/test.yml")
	if err != nil {
		t.Fatal(err)
	}
	_, step, found := strings.Cut(string(workflow), "    - name: Require real restricted ACP stream\n")
	if !found {
		t.Fatal("CI does not run restricted ACP acceptance")
	}
	step, _, _ = strings.Cut(step, "\n    - ")
	settings, script, found := strings.Cut(step, "      run: |\n")
	if !found || !strings.Contains(settings, "if: matrix.test-lane == 'partitioned'\n") || !strings.Contains(settings, "shell: bash\n") {
		t.Fatal("acceptance must run in the required partitioned lane with pipefail")
	}
	dir := t.TempDir()
	const driver = `#!/bin/sh
test "$*" = 'test/restricted-acp.broker.py RestrictedAcp.test_niwa_stream' || exit 2
printf 'Ran 1 test in 0.1s\n\n' >&2
case "$DRIVER_RESULT" in
  pass) printf 'OK\n' >&2 ;;
  skip) printf 'OK (skipped=1)\n' >&2 ;;
  fail) printf 'FAILED (failures=1)\n' >&2; exit 1 ;;
esac
`
	if err := os.WriteFile(filepath.Join(dir, "python3"), []byte(driver), 0700); err != nil {
		t.Fatal(err)
	}
	for _, result := range []string{"pass", "skip", "fail"} {
		t.Run(result, func(t *testing.T) {
			cmd := exec.Command("bash", "-eo", "pipefail", "-c", script)
			cmd.Dir = dir
			cmd.Env = append(os.Environ(), "RUNNER_TEMP="+dir, "PATH="+dir+":"+os.Getenv("PATH"), "DRIVER_RESULT="+result)
			if out, err := cmd.CombinedOutput(); (err == nil) != (result == "pass") {
				t.Fatalf("CI reported %v for driver result %s:\n%s", err, result, out)
			}
		})
	}
}
