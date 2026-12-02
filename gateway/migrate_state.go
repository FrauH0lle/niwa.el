package main

import (
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
)

// Before state_dir, private state lived in the host-writable inbox at inbox/.gateway.
func legacyStateDir(inbox string) string { return filepath.Join(inbox, ".gateway") }

// legacyStateFamily reports whether name is moved (true), discarded (false), or unknown (error).
// Trigger evidence is discarded: the host could write it, and the broker trusts it without re-verification.
func legacyStateFamily(name string) (bool, error) {
	switch {
	case name == "ledger.json", name == "checkpoints.json", name == "pending.json", name == "model-spend.json",
		strings.HasPrefix(name, "forge-"), strings.HasPrefix(name, "model-retired-"):
		return true, nil
	case strings.HasPrefix(name, "event-"), name == "broker.lock", strings.HasPrefix(name, ".write-"):
		return false, nil
	}
	return false, fmt.Errorf("inbox/.gateway contains unknown file %q; move it by hand", name)
}

// migrateState moves legacy inbox/.gateway files into state_dir. Run it with the gateway stopped.
// It refuses before any write when a file exists in both places or is not a regular file.
func migrateState(path string) error {
	c, _, err := readConfig(path)
	if err != nil {
		return err
	}
	inbox, state, err := resolvePaths(c)
	if err != nil {
		return err
	}
	old := legacyStateDir(inbox)
	if info, err := os.Lstat(old); errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil || !info.IsDir() {
		return errors.New("inbox/.gateway must be a directory")
	}
	items, err := os.ReadDir(old)
	if err != nil {
		return errors.New("cannot read inbox/.gateway")
	}
	for _, item := range items {
		if _, err := legacyStateFamily(item.Name()); err != nil {
			return err
		}
		if !item.Type().IsRegular() {
			return fmt.Errorf("inbox/.gateway/%s is not a regular file", item.Name())
		}
		if _, err := os.Lstat(filepath.Join(state, item.Name())); !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%s exists in both inbox/.gateway and state_dir; keep one", item.Name())
		}
	}
	if err := os.MkdirAll(state, 0700); err != nil {
		return errors.New("cannot create state_dir")
	}
	for _, item := range items {
		from := filepath.Join(old, item.Name())
		if keep, _ := legacyStateFamily(item.Name()); keep {
			if err := copyStateFile(from, filepath.Join(state, item.Name())); err != nil {
				return fmt.Errorf("cannot move %s: %w", item.Name(), err)
			}
		} else {
			log.Printf("migrate-state: discarding inbox/.gateway/%s", item.Name())
		}
		if err := os.Remove(from); err != nil {
			return err
		}
	}
	return os.Remove(old)
}

// copyStateFile copies rather than renames because state_dir is usually on another volume.
func copyStateFile(from, to string) error {
	data, err := os.ReadFile(from)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(to), ".write-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(f.Name(), to)
	}
	if err != nil {
		return err
	}
	dir, err := os.Open(filepath.Dir(to))
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}
