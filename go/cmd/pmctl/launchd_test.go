package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestLookupProcessManager(t *testing.T) {
	writeExecutable := func(t *testing.T, path string) {
		t.Helper()
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	tempDir := func(t *testing.T) string {
		t.Helper()
		dir, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		return dir
	}

	t.Run("NextToExecutable", func(t *testing.T) {
		appDir, pathDir := tempDir(t), tempDir(t)
		writeExecutable(t, filepath.Join(appDir, "pmctl"))
		writeExecutable(t, filepath.Join(appDir, "process-manager"))
		writeExecutable(t, filepath.Join(pathDir, "process-manager"))
		t.Setenv("PATH", pathDir)

		got, err := lookupProcessManager(filepath.Join(appDir, "pmctl"))
		if err != nil {
			t.Fatal(err)
		}
		if want := filepath.Join(appDir, "process-manager"); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	})

	t.Run("ThroughSymlink", func(t *testing.T) {
		appDir, pathDir := tempDir(t), tempDir(t)
		writeExecutable(t, filepath.Join(appDir, "pmctl"))
		writeExecutable(t, filepath.Join(appDir, "process-manager"))
		if err := os.Symlink(filepath.Join(appDir, "pmctl"), filepath.Join(pathDir, "pmctl")); err != nil {
			t.Fatal(err)
		}
		t.Setenv("PATH", pathDir)

		got, err := lookupProcessManager(filepath.Join(pathDir, "pmctl"))
		if err != nil {
			t.Fatal(err)
		}
		if want := filepath.Join(appDir, "process-manager"); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	})

	t.Run("FallbackToPath", func(t *testing.T) {
		binDir, pathDir := tempDir(t), tempDir(t)
		writeExecutable(t, filepath.Join(binDir, "pmctl"))
		writeExecutable(t, filepath.Join(pathDir, "process-manager"))
		t.Setenv("PATH", pathDir)

		got, err := lookupProcessManager(filepath.Join(binDir, "pmctl"))
		if err != nil {
			t.Fatal(err)
		}
		if want := filepath.Join(pathDir, "process-manager"); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	})

	t.Run("NotFound", func(t *testing.T) {
		binDir := tempDir(t)
		writeExecutable(t, filepath.Join(binDir, "pmctl"))
		t.Setenv("PATH", tempDir(t))

		if got, err := lookupProcessManager(filepath.Join(binDir, "pmctl")); err == nil {
			t.Errorf("got %q, want an error", got)
		}
	})
}
