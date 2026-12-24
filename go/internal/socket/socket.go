package socket

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"
)

// Path returns the location of the unix domain socket on which the daemon serves the clients.
// The menu bar app has the same path in RemoteProcessClient.swift.
func Path() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("locate the socket: %w", err)
	}
	return filepath.Join(dir, "ProcessManagerBar", "process-manager.sock"), nil
}

// Listen listens on the unix domain socket. The socket left by a daemon that didn't exit cleanly is replaced,
// but the one in use is kept and an error is returned.
func Listen(path string) (net.Listener, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, fmt.Errorf("create the directory of the socket: %w", err)
	}
	conn, err := net.Dial("unix", path)
	switch {
	case err == nil:
		_ = conn.Close()
		return nil, fmt.Errorf("another process-manager is listening on %s", path)
	case errors.Is(err, syscall.ECONNREFUSED):
		if err := os.Remove(path); err != nil {
			return nil, fmt.Errorf("remove the stale socket: %w", err)
		}
	}
	return net.Listen("unix", path)
}
