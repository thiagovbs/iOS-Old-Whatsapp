//go:build ipod_link

package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestRemovingPrincipalKeepsSecondaryAccountFiles(t *testing.T) {
	root := t.TempDir()
	other := filepath.Join(root, "other")
	if err := os.Mkdir(other, 0700); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{
		filepath.Join(root, "session.sqlite"), filepath.Join(root, "history.sqlite-wal"),
		filepath.Join(other, "session.sqlite"), filepath.Join(other, "history.sqlite"),
	} {
		if err := os.WriteFile(path, []byte("test"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := removeLocalLinkAccount(filepath.Join(root, "session.sqlite")); err != "" {
		t.Fatal(err)
	}
	for _, file := range []string{"session.sqlite", "history.sqlite-wal"} {
		if _, err := os.Stat(filepath.Join(root, file)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("principal file %s survived: %v", file, err)
		}
	}
	for _, file := range []string{"session.sqlite", "history.sqlite"} {
		if _, err := os.Stat(filepath.Join(other, file)); err != nil {
			t.Fatalf("secondary account file %s unavailable: %v", file, err)
		}
	}
}
