package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRead(t *testing.T) {
	read := func(t *testing.T, body string) (*Configuration, error) {
		t.Helper()
		path := filepath.Join(t.TempDir(), "process.yaml")
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		return Read(path)
	}

	t.Run("TypeDefaultsToService", func(t *testing.T) {
		cfg, err := read(t, "processes:\n  - name: http\n    command: [\"true\"]\n")
		if err != nil {
			t.Fatal(err)
		}
		if got := cfg.Processes[0].Type; got != ProcessTypeService {
			t.Errorf("Type = %q, want %q", got, ProcessTypeService)
		}
	})

	t.Run("Oneshot", func(t *testing.T) {
		cfg, err := read(t, "processes:\n  - name: migrate\n    type: oneshot\n    restart_on_failure: true\n  - name: seed\n    type: oneshot\n")
		if err != nil {
			t.Fatal(err)
		}
		if got := cfg.Processes[0]; got.Type != ProcessTypeOneshot || !got.RestartOnFailure {
			t.Errorf("unexpected config: %+v", got)
		}
		if cfg.Processes[1].RestartOnFailure {
			t.Error("RestartOnFailure must default to false")
		}
	})

	t.Run("EnvFile", func(t *testing.T) {
		cfg, err := read(t, "processes:\n  - name: http\n    command: [\"true\"]\n    env_file: .env\n")
		if err != nil {
			t.Fatal(err)
		}
		if got := cfg.Processes[0].EnvFile; got != ".env" {
			t.Errorf("EnvFile = %q, want %q", got, ".env")
		}
	})

	t.Run("Group", func(t *testing.T) {
		cfg, err := read(t, "processes:\n  - name: http\n    group: myapp\n  - name: db\n")
		if err != nil {
			t.Fatal(err)
		}
		if got := cfg.Processes[0].Group; got != "myapp" {
			t.Errorf("Group = %q, want %q", got, "myapp")
		}
		if got := cfg.Processes[1].Group; got != "" {
			t.Errorf("Group = %q, want empty", got)
		}
	})

	t.Run("UnknownType", func(t *testing.T) {
		if _, err := read(t, "processes:\n  - name: migrate\n    type: one-shot\n"); err == nil {
			t.Error("expected an error for an unknown type")
		}
	})
}
