package socket

import (
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestPath(t *testing.T) {
	t.Setenv("HOME", "/Users/me")

	got, err := Path()
	if err != nil {
		t.Fatal(err)
	}
	if want := "/Users/me/Library/Application Support/ProcessManagerBar/process-manager.sock"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

func TestListen(t *testing.T) {
	// t.TempDir is too long for the path of a unix domain socket.
	socketPath := func(t *testing.T) string {
		t.Helper()
		dir, err := os.MkdirTemp("/tmp", "pm")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(dir) })
		return filepath.Join(dir, "Application Support", "pm.sock")
	}

	t.Run("CreatesDirectory", func(t *testing.T) {
		path := socketPath(t)
		ln, err := Listen(path)
		if err != nil {
			t.Fatal(err)
		}
		conn, err := net.Dial("unix", path)
		if err != nil {
			t.Fatal(err)
		}
		_ = conn.Close()
		if err := ln.Close(); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Errorf("the socket must be removed on close: %v", err)
		}
	})

	t.Run("InUse", func(t *testing.T) {
		path := socketPath(t)
		ln, err := Listen(path)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()

		if second, err := Listen(path); err == nil {
			_ = second.Close()
			t.Fatal("expected an error while another listener is alive")
		}
		conn, err := net.Dial("unix", path)
		if err != nil {
			t.Fatalf("the first listener must be kept: %v", err)
		}
		_ = conn.Close()
	})

	t.Run("Stale", func(t *testing.T) {
		path := socketPath(t)
		ln, err := Listen(path)
		if err != nil {
			t.Fatal(err)
		}
		ln.(*net.UnixListener).SetUnlinkOnClose(false)
		_ = ln.Close()
		if _, err := os.Stat(path); err != nil {
			t.Fatal(err)
		}

		ln, err = Listen(path)
		if err != nil {
			t.Fatal(err)
		}
		_ = ln.Close()
	})
}
