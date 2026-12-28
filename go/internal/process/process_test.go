package process

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"google.golang.org/grpc/status"

	"go.f110.dev/ProcessManagerBar/go/internal/config"
	"go.f110.dev/ProcessManagerBar/proto"
)

func TestOneshot(t *testing.T) {
	t.Run("Success", func(t *testing.T) {
		m := newTestManager(t, oneshot("exit 0", false))
		before := time.Now()
		start(t, m)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_STOP)

		st := statusOf(t, m)
		if st.GetType() != proto.ProcessType_PROCESS_TYPE_ONESHOT {
			t.Errorf("Type = %v", st.GetType())
		}
		if got := st.GetLastRunAt().AsTime(); got.Before(before) || got.After(time.Now()) {
			t.Errorf("LastRunAt = %v", got)
		}
	})

	t.Run("FailureStaysFailed", func(t *testing.T) {
		cfg := oneshot("echo run >> runs; exit 3", false)
		cfg.Dir = t.TempDir()
		m := newTestManager(t, cfg)
		start(t, m)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_FAILED)
		time.Sleep(5 * restartDelay)
		if got := countRuns(t, cfg.Dir); got != 1 {
			t.Errorf("runs = %d, want 1", got)
		}

		start(t, m)
		waitRuns(t, cfg.Dir, 2)
	})

	t.Run("RestartOnFailureUntilSuccess", func(t *testing.T) {
		cfg := oneshot("echo run >> runs; test $(wc -l < runs) -ge 3", true)
		cfg.Dir = t.TempDir()
		m := newTestManager(t, cfg)
		start(t, m)
		waitRuns(t, cfg.Dir, 3)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_STOP)
		time.Sleep(5 * restartDelay)
		if got := countRuns(t, cfg.Dir); got != 3 {
			t.Errorf("runs = %d, want 3", got)
		}
	})

	t.Run("StopIsNotFailure", func(t *testing.T) {
		m := newTestManager(t, oneshot("exec sleep 30", true))
		start(t, m)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_RUNNING)
		stop(t, m)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_STOP)
	})

	t.Run("ExecutableNotFound", func(t *testing.T) {
		m := newTestManager(t, config.ProcessConfig{Name: testName, Type: config.ProcessTypeOneshot, Command: []string{"/nonexistent"}})
		if _, err := m.Start(context.Background(), startRequest()); err == nil {
			t.Fatal("expected an error")
		}
		st := statusOf(t, m)
		if st.GetState() != proto.ProcessState_PROCESS_STATE_FAILED {
			t.Errorf("State = %v", st.GetState())
		}
		if st.HasLastRunAt() {
			t.Error("LastRunAt must not be set when the command was never executed")
		}
	})
}

func TestStopCancelsPendingRestart(t *testing.T) {
	for _, typ := range []config.ProcessType{config.ProcessTypeService, config.ProcessTypeOneshot} {
		t.Run(string(typ), func(t *testing.T) {
			old := restartDelay
			restartDelay = 300 * time.Millisecond
			t.Cleanup(func() { restartDelay = old })

			cfg := oneshot("echo run >> runs; exit 1", true)
			cfg.Type = typ
			cfg.Dir = t.TempDir()
			m := newTestManager(t, cfg)
			start(t, m)
			p, err := m.lookup(testName)
			if err != nil {
				t.Fatal(err)
			}
			eventually(t, func() bool {
				p.mu.Lock()
				defer p.mu.Unlock()
				return p.restartTimer != nil
			})
			stop(t, m)
			time.Sleep(2 * restartDelay)
			if got := countRuns(t, cfg.Dir); got != 1 {
				t.Errorf("runs = %d, want 1", got)
			}
		})
	}
}

func TestRestart(t *testing.T) {
	t.Run("FailsToStart", func(t *testing.T) {
		script := filepath.Join(t.TempDir(), "run.sh")
		if err := os.WriteFile(script, []byte("#!/bin/sh\nexec sleep 30\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		m := newTestManager(t, config.ProcessConfig{Name: testName, Type: config.ProcessTypeService, Command: []string{script}})
		start(t, m)
		if err := os.Remove(script); err != nil {
			t.Fatal(err)
		}

		err := restart(m)
		if got, want := status.Convert(err).Message(), "executable not found: "+script; got != want {
			t.Errorf("error = %q, want %q", got, want)
		}
		if got := statusOf(t, m).GetState(); got != proto.ProcessState_PROCESS_STATE_STOP {
			t.Errorf("State = %v", got)
		}
	})

	t.Run("ReturnsAfterStart", func(t *testing.T) {
		m := newTestManager(t, oneshot("exec sleep 30", false))
		start(t, m)
		before := statusOf(t, m).GetStartedAt().AsTime()
		if err := restart(m); err != nil {
			t.Fatal(err)
		}
		if got := statusOf(t, m).GetStartedAt().AsTime(); !got.After(before) {
			t.Errorf("StartedAt = %v, want after %v", got, before)
		}
	})

	t.Run("InterruptedByStop", func(t *testing.T) {
		cfg := oneshot("trap 'sleep 0.5; exit 0' TERM; echo run >> runs; while :; do sleep 0.05; done", false)
		cfg.Dir = t.TempDir()
		m := newTestManager(t, cfg)
		start(t, m)
		waitRuns(t, cfg.Dir, 1)

		done := make(chan error, 1)
		go func() { done <- restart(m) }()
		p, err := m.lookup(testName)
		if err != nil {
			t.Fatal(err)
		}
		eventually(t, func() bool {
			state, _ := p.State()
			return state == stateRestarting
		})
		stop(t, m)
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("restart didn't return")
		}
		if got := countRuns(t, cfg.Dir); got != 1 {
			t.Errorf("runs = %d, want 1", got)
		}
	})
}

func TestServiceRestartsOnFailure(t *testing.T) {
	cfg := oneshot("echo run >> runs; exit 1", false)
	cfg.Type = config.ProcessTypeService
	cfg.Dir = t.TempDir()
	m := newTestManager(t, cfg)
	start(t, m)
	waitRuns(t, cfg.Dir, 2)

	st := statusOf(t, m)
	if st.GetType() != proto.ProcessType_PROCESS_TYPE_SERVICE {
		t.Errorf("Type = %v", st.GetType())
	}
	if st.HasLastRunAt() {
		t.Error("LastRunAt is only for oneshot")
	}
}

func TestEnvFile(t *testing.T) {
	t.Run("AppliedAndOverridesParent", func(t *testing.T) {
		t.Setenv("PM_TEST_INHERITED", "from_parent")
		dir := t.TempDir()
		env := "# comment\nPM_TEST_INHERITED=from_file\nPM_TEST_NEW=added\nPM_TEST_QUOTED=\"hello world\"\n"
		if err := os.WriteFile(filepath.Join(dir, "dev.env"), []byte(env), 0o644); err != nil {
			t.Fatal(err)
		}
		cfg := oneshot(`printf '%s|%s|%s' "$PM_TEST_INHERITED" "$PM_TEST_NEW" "$PM_TEST_QUOTED" > out`, false)
		cfg.Dir = dir
		cfg.EnvFile = "dev.env"
		m := newTestManager(t, cfg)
		start(t, m)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_STOP)
		if got := readOut(t, dir); got != "from_file|added|hello world" {
			t.Errorf("out = %q", got)
		}
	})

	t.Run("PathExpandsDir", func(t *testing.T) {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "dev.env"), []byte("PM_TEST_DIR=expanded\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		cfg := oneshot(`printf '%s' "$PM_TEST_DIR" > out`, false)
		cfg.Dir = dir
		cfg.EnvFile = "$DIR/dev.env"
		m := newTestManager(t, cfg)
		start(t, m)
		waitState(t, m, proto.ProcessState_PROCESS_STATE_STOP)
		if got := readOut(t, dir); got != "expanded" {
			t.Errorf("out = %q", got)
		}
	})

	t.Run("MissingFile", func(t *testing.T) {
		cfg := oneshot("true", false)
		cfg.Dir = t.TempDir()
		cfg.EnvFile = "missing.env"
		m := newTestManager(t, cfg)
		if _, err := m.Start(context.Background(), startRequest()); err == nil {
			t.Fatal("expected an error")
		}
	})

	t.Run("InvalidLine", func(t *testing.T) {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "dev.env"), []byte("NOT_A_PAIR\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		cfg := oneshot("true", false)
		cfg.Dir = dir
		cfg.EnvFile = "dev.env"
		m := newTestManager(t, cfg)
		if _, err := m.Start(context.Background(), startRequest()); err == nil {
			t.Fatal("expected an error")
		}
	})
}

func readOut(t *testing.T, dir string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "out"))
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestStatusGroup(t *testing.T) {
	cfg := oneshot("exit 0", false)
	cfg.Group = "myapp"
	if got := statusOf(t, newTestManager(t, cfg)).GetGroup(); got != "myapp" {
		t.Errorf("Group = %q, want %q", got, "myapp")
	}
	if statusOf(t, newTestManager(t, oneshot("exit 0", false))).HasGroup() {
		t.Error("Group must not be set when it is not configured")
	}
}

func TestLastRunStore(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", "last-run.json")
	now := time.Now()
	if err := OpenLastRunStore(path).Set(testName, now); err != nil {
		t.Fatal(err)
	}
	if got := OpenLastRunStore(path).Get(testName); !got.Equal(now) {
		t.Errorf("Get = %v, want %v", got, now)
	}

	if err := os.WriteFile(path, []byte("broken"), 0o644); err != nil {
		t.Fatal(err)
	}
	s := OpenLastRunStore(path)
	if got := s.Get(testName); !got.IsZero() {
		t.Errorf("Get = %v, want zero", got)
	}
	if err := s.Set(testName, now); err != nil {
		t.Fatal(err)
	}
}

func TestMain(m *testing.M) {
	restartDelay = 50 * time.Millisecond
	os.Exit(m.Run())
}

const testName = "job"

func oneshot(script string, restartOnFailure bool) config.ProcessConfig {
	return config.ProcessConfig{
		Name:             testName,
		Type:             config.ProcessTypeOneshot,
		RestartOnFailure: restartOnFailure,
		Command:          []string{"/bin/sh", "-c", script},
	}
}

func newTestManager(t *testing.T, cfg config.ProcessConfig) *Manager {
	t.Helper()
	store := OpenLastRunStore(filepath.Join(t.TempDir(), "last-run.json"))
	m := NewManager(&config.Configuration{Processes: []config.ProcessConfig{cfg}}, "", store)
	t.Cleanup(func() {
		m.StopAll()
		eventually(t, func() bool {
			p, _ := m.lookup(testName)
			p.mu.Lock()
			defer p.mu.Unlock()
			return p.cmd == nil
		})
	})
	return m
}

func startRequest() *proto.RequestStart {
	return proto.RequestStart_builder{Name: new(testName)}.Build()
}

func start(t *testing.T, m *Manager) {
	t.Helper()
	if _, err := m.Start(context.Background(), startRequest()); err != nil {
		t.Fatal(err)
	}
}

func stop(t *testing.T, m *Manager) {
	t.Helper()
	if _, err := m.Stop(context.Background(), proto.RequestStop_builder{Name: new(testName)}.Build()); err != nil {
		t.Fatal(err)
	}
}

func restart(m *Manager) error {
	_, err := m.Restart(context.Background(), proto.RequestRestart_builder{Name: new(testName)}.Build())
	return err
}

func statusOf(t *testing.T, m *Manager) *proto.ProcessStatus {
	t.Helper()
	res, err := m.Status(context.Background(), proto.RequestStatus_builder{Name: new(testName)}.Build())
	if err != nil {
		t.Fatal(err)
	}
	return res.GetProcesses()[0]
}

func waitState(t *testing.T, m *Manager, want proto.ProcessState) {
	t.Helper()
	eventually(t, func() bool { return statusOf(t, m).GetState() == want })
}

func countRuns(t *testing.T, dir string) int {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "runs"))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return len(data) / len("run\n")
}

func waitRuns(t *testing.T, dir string, want int) {
	t.Helper()
	eventually(t, func() bool { return countRuns(t, dir) >= want })
}

func eventually(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatal("condition was not satisfied in time")
		}
		time.Sleep(5 * time.Millisecond)
	}
}
