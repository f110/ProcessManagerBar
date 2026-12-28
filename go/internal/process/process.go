package process

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/fsnotify/fsnotify"

	"go.f110.dev/ProcessManagerBar/go/internal/config"
)

const (
	probeInterval = 2 * time.Second
	probeTimeout  = 2 * time.Second
)

var restartDelay = 2 * time.Second

var ignoredDirNames = map[string]struct{}{
	".git":         {},
	"node_modules": {},
	"vendor":       {},
	".build":       {},
	"__pycache__":  {},
	".svn":         {},
	".hg":          {},
	".idea":        {},
	".jj":          {},
}

type processState int

const (
	stateStopped processState = iota
	stateRunning
	stateStopping
	stateRestarting
	stateNeedsRestart
	stateStarting
	stateFailed
	stateWaitingRestart
)

type managedProcess struct {
	cfg         config.ProcessConfig
	maxLogLines int
	notify      func()
	lastRuns    *LastRunStore

	mu             sync.Mutex
	cmd            *exec.Cmd
	startedAt      time.Time
	logFile        *os.File
	logSink        *logSink
	watcher        *fsnotify.Watcher
	cancelWait     context.CancelFunc
	cancelProbe    context.CancelFunc
	restartTimer   *time.Timer
	restartWaiters []chan error

	state processState // guarded by mu
}

func newManagedProcess(cfg config.ProcessConfig, maxLogLines int, notify func(), lastRuns *LastRunStore) *managedProcess {
	if notify == nil {
		notify = func() {}
	}
	return &managedProcess{
		cfg:         cfg,
		maxLogLines: maxLogLines,
		notify:      notify,
		lastRuns:    lastRuns,
		logSink:     newLogSink(maxLogLines),
	}
}

func (p *managedProcess) Name() string {
	return p.cfg.Name
}

func (p *managedProcess) Group() string {
	return p.cfg.Group
}

func (p *managedProcess) Command() []string {
	return p.cfg.Command
}

func (p *managedProcess) State() (state processState, startedAt time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.state, p.startedAt
}

func (p *managedProcess) LogSnapshot() []byte {
	return p.logSink.Snapshot()
}

func (p *managedProcess) SubscribeLogs() (<-chan []byte, func()) {
	return p.logSink.Subscribe()
}

func (p *managedProcess) isOneshot() bool {
	return p.cfg.Type == config.ProcessTypeOneshot
}

func (p *managedProcess) Start() error {
	p.mu.Lock()
	switch p.state {
	case stateStopped, stateFailed, stateWaitingRestart:
	default:
		p.mu.Unlock()
		return nil
	}
	err := p.startLocked()
	p.mu.Unlock()
	p.notify()
	return err
}

func (p *managedProcess) startLocked() error {
	p.cancelRestartLocked()
	err := p.execLocked()
	if err != nil && p.isOneshot() {
		p.state = stateFailed
	}
	return err
}

func (p *managedProcess) execLocked() error {
	if len(p.cfg.Command) == 0 {
		return errors.New("command is empty")
	}

	expandedDir := expandTilde(p.cfg.Dir)
	executable := expandTilde(p.cfg.Command[0])

	resolved, err := resolveExecutable(executable, expandedDir)
	if err != nil {
		return err
	}

	args := make([]string, 0, len(p.cfg.Command)-1)
	for _, a := range p.cfg.Command[1:] {
		args = append(args, expandTilde(strings.ReplaceAll(a, "$DIR", expandedDir)))
	}

	cmd := exec.Command(resolved, args...)
	cmd.Dir = expandedDir
	env, err := buildEnv(p.cfg.EnvFile, expandedDir)
	if err != nil {
		return err
	}
	cmd.Env = env
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	if p.cfg.LogFile != "" {
		expandedPath := expandTilde(p.cfg.LogFile)
		if err := os.MkdirAll(filepath.Dir(expandedPath), 0o755); err != nil {
			return fmt.Errorf("create log dir: %w", err)
		}
		f, err := os.OpenFile(expandedPath, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o644)
		if err != nil {
			return fmt.Errorf("open log file: %w", err)
		}
		p.logFile = f
	}

	p.logSink.setLogFile(p.logFile)
	cmd.Stdout = p.logSink
	cmd.Stderr = p.logSink

	log.Printf("[%s] starting process: %s %s", p.cfg.Name, resolved, strings.Join(args, " "))
	if err := cmd.Start(); err != nil {
		if p.logFile != nil {
			p.logFile.Close()
			p.logFile = nil
		}
		return fmt.Errorf("start process: %w", err)
	}

	p.cmd = cmd
	probePorts := validProbePorts(p.cfg.ProbePorts)
	if len(probePorts) > 0 {
		p.state = stateStarting
	} else {
		p.state = stateRunning
	}
	p.startedAt = time.Now()
	if p.isOneshot() {
		if err := p.lastRuns.Set(p.cfg.Name, p.startedAt); err != nil {
			log.Printf("[%s] save last run time failed: %v", p.cfg.Name, err)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	p.cancelWait = cancel

	log.Printf("[%s] process started (pid=%d)", p.cfg.Name, cmd.Process.Pid)

	if p.cfg.Watch {
		if err := p.startWatchingLocked(expandedDir); err != nil {
			log.Printf("[%s] file watch failed: %v", p.cfg.Name, err)
		}
	}

	if len(probePorts) > 0 {
		probeCtx, cancelProbe := context.WithCancel(context.Background())
		p.cancelProbe = cancelProbe
		go p.probeLoop(probeCtx, probePorts)
	}

	go p.waitProcess(ctx, cmd)
	return nil
}

func (p *managedProcess) probeLoop(ctx context.Context, ports []int) {
	addrs := make([]string, len(ports))
	for i, port := range ports {
		addrs[i] = net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
	}
	t := time.NewTicker(probeInterval)
	defer t.Stop()
	for {
		ok, failed := probeAll(ctx, addrs)
		changed := false
		p.mu.Lock()
		switch p.state {
		case stateStarting:
			if ok {
				p.state = stateRunning
				changed = true
				log.Printf("[%s] probe ok (%s)", p.cfg.Name, strings.Join(addrs, ","))
			}
		case stateRunning:
			if !ok {
				p.state = stateStarting
				changed = true
				log.Printf("[%s] probe failed (%s)", p.cfg.Name, failed)
			}
		}
		p.mu.Unlock()
		if changed {
			p.notify()
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func probeAll(ctx context.Context, addrs []string) (bool, string) {
	for _, addr := range addrs {
		if !dialProbe(ctx, addr) {
			return false, addr
		}
	}
	return true, ""
}

func dialProbe(ctx context.Context, addr string) bool {
	dialer := net.Dialer{Timeout: probeTimeout}
	dialCtx, cancel := context.WithTimeout(ctx, probeTimeout)
	defer cancel()
	conn, err := dialer.DialContext(dialCtx, "tcp", addr)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

func validProbePorts(ports []int) []int {
	out := make([]int, 0, len(ports))
	for _, p := range ports {
		if p > 0 {
			out = append(out, p)
		}
	}
	return out
}

func (p *managedProcess) waitProcess(ctx context.Context, cmd *exec.Cmd) {
	err := cmd.Wait()

	p.mu.Lock()
	exitCode := 0
	if cmd.ProcessState != nil {
		exitCode = cmd.ProcessState.ExitCode()
	}
	p.cmd = nil
	p.startedAt = time.Time{}
	p.stopWatchingLocked()
	if p.cancelProbe != nil {
		p.cancelProbe()
		p.cancelProbe = nil
	}
	if p.logFile != nil {
		p.logFile.Close()
		p.logFile = nil
		p.logSink.setLogFile(nil)
	}

	prev := p.state
	waiters := p.restartWaiters
	p.restartWaiters = nil
	var restartErr error
	defer func() {
		for _, w := range waiters {
			w <- restartErr
		}
	}()
	failed := (exitCode != 0 || err != nil) && prev != stateRestarting && prev != stateStopping
	p.state = stateStopped
	switch {
	case !failed:
	case !p.isOneshot():
		p.scheduleRestartLocked()
	case p.cfg.RestartOnFailure:
		p.state = stateWaitingRestart
		p.scheduleRestartLocked()
	default:
		p.state = stateFailed
	}
	p.mu.Unlock()
	p.notify()

	select {
	case <-ctx.Done():
		return
	default:
	}

	log.Printf("[%s] process stopped (exit=%d, err=%v)", p.cfg.Name, exitCode, err)

	if prev == stateRestarting {
		if restartErr = p.Start(); restartErr != nil {
			log.Printf("[%s] restart failed: %v", p.cfg.Name, restartErr)
		}
	}
}

// scheduleRestartLocked must be called with p.mu held.
func (p *managedProcess) scheduleRestartLocked() {
	var t *time.Timer
	t = time.AfterFunc(restartDelay, func() {
		p.mu.Lock()
		if p.restartTimer != t {
			p.mu.Unlock()
			return
		}
		err := p.startLocked()
		p.mu.Unlock()
		p.notify()
		if err != nil {
			log.Printf("[%s] auto-restart failed: %v", p.cfg.Name, err)
		}
	})
	p.restartTimer = t
}

// cancelRestartLocked must be called with p.mu held.
func (p *managedProcess) cancelRestartLocked() bool {
	if p.restartTimer == nil {
		return false
	}
	p.restartTimer.Stop()
	p.restartTimer = nil
	return true
}

func (p *managedProcess) Stop() error {
	p.mu.Lock()
	if p.cancelRestartLocked() {
		if p.isOneshot() {
			p.state = stateFailed
		}
		p.mu.Unlock()
		p.notify()
		log.Printf("[%s] pending restart canceled", p.cfg.Name)
		return nil
	}
	if p.state == stateStopped || p.cmd == nil {
		p.mu.Unlock()
		return nil
	}
	p.state = stateStopping
	cmd := p.cmd
	p.mu.Unlock()
	p.notify()
	return p.terminate(cmd)
}

// Restart returns after the process is started again, or after Stop interrupts the restart.
func (p *managedProcess) Restart(ctx context.Context) error {
	p.mu.Lock()
	if p.state == stateStopped || p.cmd == nil {
		p.mu.Unlock()
		return p.Start()
	}
	p.state = stateRestarting
	done := make(chan error, 1)
	p.restartWaiters = append(p.restartWaiters, done)
	cmd := p.cmd
	p.mu.Unlock()
	p.notify()
	if err := p.terminate(cmd); err != nil {
		return err
	}
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (p *managedProcess) terminate(cmd *exec.Cmd) error {
	if cmd.Process == nil {
		return nil
	}
	pid := cmd.Process.Pid
	if err := syscall.Kill(-pid, syscall.SIGTERM); err != nil {
		_ = cmd.Process.Signal(syscall.SIGTERM)
	}
	go func() {
		time.Sleep(3 * time.Second)
		p.mu.Lock()
		stillRunning := p.cmd == cmd && p.state != stateStopped
		p.mu.Unlock()
		if stillRunning {
			_ = syscall.Kill(-pid, syscall.SIGKILL)
		}
	}()
	return nil
}

func (p *managedProcess) markNeedsRestart() {
	p.mu.Lock()
	changed := false
	if p.state == stateRunning || p.state == stateStarting {
		p.state = stateNeedsRestart
		changed = true
	}
	p.mu.Unlock()
	if changed {
		p.notify()
	}
}

// startWatchingLocked must be called with p.mu held.
func (p *managedProcess) startWatchingLocked(dir string) error {
	w, err := fsnotify.NewWatcher()
	if err != nil {
		return err
	}
	if err := addWatchRecursive(w, dir); err != nil {
		w.Close()
		return err
	}
	p.watcher = w
	go p.watchLoop(w)
	return nil
}

// stopWatchingLocked must be called with p.mu held.
func (p *managedProcess) stopWatchingLocked() {
	if p.watcher != nil {
		p.watcher.Close()
		p.watcher = nil
	}
}

func (p *managedProcess) watchLoop(w *fsnotify.Watcher) {
	for {
		select {
		case ev, ok := <-w.Events:
			if !ok {
				return
			}
			if shouldIgnorePath(ev.Name) {
				continue
			}
			if ev.Op&fsnotify.Create != 0 {
				if info, err := os.Stat(ev.Name); err == nil && info.IsDir() {
					_ = addWatchRecursive(w, ev.Name)
				}
			}
			log.Printf("[%s] file changed: %s", p.cfg.Name, ev.Name)
			if ev.Op&(fsnotify.Write|fsnotify.Create|fsnotify.Remove|fsnotify.Rename) != 0 {
				p.markNeedsRestart()
			}
		case err, ok := <-w.Errors:
			if !ok {
				return
			}
			log.Printf("[%s] watch error: %v", p.cfg.Name, err)
		}
	}
}

func addWatchRecursive(w *fsnotify.Watcher, root string) error {
	return filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if !d.IsDir() {
			return nil
		}
		if path != root {
			if _, ignore := ignoredDirNames[d.Name()]; ignore {
				return filepath.SkipDir
			}
		}
		if err := w.Add(path); err != nil {
			return nil
		}
		return nil
	})
}

func shouldIgnorePath(path string) bool {
	for _, part := range strings.Split(path, string(os.PathSeparator)) {
		if _, ignore := ignoredDirNames[part]; ignore {
			return true
		}
	}
	return false
}

// LastRunStore persists when each oneshot process was last started.
type LastRunStore struct {
	path string

	mu   sync.Mutex
	runs map[string]time.Time
}

// OpenLastRunStore loads the store from path. An unreadable file is treated as
// empty because losing the history must not prevent the daemon from starting.
func OpenLastRunStore(path string) *LastRunStore {
	s := &LastRunStore{path: path, runs: make(map[string]time.Time)}
	data, err := os.ReadFile(path)
	if err != nil {
		if !os.IsNotExist(err) {
			log.Printf("read last run times: %v", err)
		}
		return s
	}
	runs := make(map[string]time.Time)
	if err := json.Unmarshal(data, &runs); err != nil {
		log.Printf("parse last run times in %s: %v", path, err)
		return s
	}
	if runs != nil {
		s.runs = runs
	}
	return s
}

// DefaultLastRunPath returns the location of the store for the configuration
// file. Each configuration file has its own store so that daemons running with
// different configurations don't overwrite each other.
func DefaultLastRunPath(configPath string) (string, error) {
	abs, err := filepath.Abs(configPath)
	if err != nil {
		return "", err
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "ProcessManagerBar", fmt.Sprintf("last-run-%x.json", sha256.Sum256([]byte(abs)))), nil
}

// Get returns the zero time if the process has never run.
func (s *LastRunStore) Get(name string) time.Time {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.runs[name]
}

func (s *LastRunStore) Set(name string, at time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.runs[name] = at
	data, err := json.Marshal(s.runs)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.path), 0o755); err != nil {
		return err
	}
	tmp := s.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, s.path)
}

func resolveExecutable(executable, dir string) (string, error) {
	if strings.Contains(executable, "/") {
		full := executable
		if !filepath.IsAbs(full) {
			full = filepath.Join(dir, full)
		}
		if !isExecutable(full) {
			return "", fmt.Errorf("executable not found: %s", executable)
		}
		return full, nil
	}
	resolved, err := exec.LookPath(executable)
	if err != nil {
		return "", fmt.Errorf("executable not found in PATH: %s", executable)
	}
	return resolved, nil
}

func isExecutable(path string) bool {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	return info.Mode()&0o111 != 0
}

func expandTilde(path string) string {
	if !strings.HasPrefix(path, "~") {
		return path
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return path
	}
	if path == "~" {
		return home
	}
	if strings.HasPrefix(path, "~/") {
		return filepath.Join(home, path[2:])
	}
	return path
}

// buildEnv merges the current environment with the variables defined in
// envFile. Variables from the file override inherited ones.
func buildEnv(envFile, dir string) ([]string, error) {
	env := make(map[string]string)
	for _, kv := range os.Environ() {
		if k, v, ok := strings.Cut(kv, "="); ok {
			env[k] = v
		}
	}
	if envFile != "" {
		absDir, err := filepath.Abs(dir)
		if err != nil {
			return nil, fmt.Errorf("resolve dir: %w", err)
		}
		path := expandTilde(strings.ReplaceAll(envFile, "$DIR", absDir))
		if !filepath.IsAbs(path) {
			path = filepath.Join(absDir, path)
		}
		vars, err := parseEnvFile(path)
		if err != nil {
			return nil, err
		}
		maps.Copy(env, vars)
	}
	keys := make([]string, 0, len(env))
	for k := range env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]string, len(keys))
	for i, k := range keys {
		out[i] = k + "=" + env[k]
	}
	return out, nil
}

func parseEnvFile(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read env file: %w", err)
	}
	vars := make(map[string]string)
	i := 0
	for line := range strings.SplitSeq(string(data), "\n") {
		i++
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		line = strings.TrimPrefix(line, "export ")
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("%s:%d: expected KEY=VALUE", path, i)
		}
		key = strings.TrimSpace(key)
		if key == "" {
			return nil, fmt.Errorf("%s:%d: key is empty", path, i)
		}
		vars[key] = unquoteValue(strings.TrimSpace(value))
	}
	return vars, nil
}

func unquoteValue(value string) string {
	if len(value) < 2 {
		return value
	}
	first, last := value[0], value[len(value)-1]
	if (first == '"' && last == '"') || (first == '\'' && last == '\'') {
		return value[1 : len(value)-1]
	}
	return value
}

// logSink captures process stdout/stderr, writes it to an optional log file,
// and keeps a rolling buffer of the last N lines for retrieval.
type logSink struct {
	mu       sync.Mutex
	maxLines int
	buf      bytes.Buffer
	logFile  *os.File
	subs     map[chan []byte]struct{}
}

func newLogSink(maxLines int) *logSink {
	if maxLines <= 0 {
		maxLines = config.DefaultMaxLogLines
	}
	return &logSink{maxLines: maxLines, subs: make(map[chan []byte]struct{})}
}

func (s *logSink) setLogFile(f *os.File) {
	s.mu.Lock()
	s.logFile = f
	s.mu.Unlock()
}

func (s *logSink) Write(p []byte) (int, error) {
	s.mu.Lock()
	s.buf.Write(p)
	trimBufferLocked(&s.buf, s.maxLines)
	f := s.logFile
	if len(s.subs) > 0 {
		chunk := make([]byte, len(p))
		copy(chunk, p)
		for ch := range s.subs {
			select {
			case ch <- chunk:
			default:
			}
		}
	}
	s.mu.Unlock()
	if f != nil {
		_, _ = f.Write(p)
	}
	return len(p), nil
}

func (s *logSink) Snapshot() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]byte, s.buf.Len())
	copy(out, s.buf.Bytes())
	return out
}

// Subscribe returns a channel that receives newly written log chunks until the
// returned cancel function is called. Slow subscribers will drop chunks.
func (s *logSink) Subscribe() (<-chan []byte, func()) {
	ch := make(chan []byte, 64)
	s.mu.Lock()
	s.subs[ch] = struct{}{}
	s.mu.Unlock()
	cancel := func() {
		s.mu.Lock()
		if _, ok := s.subs[ch]; ok {
			delete(s.subs, ch)
			close(ch)
		}
		s.mu.Unlock()
	}
	return ch, cancel
}

func trimBufferLocked(buf *bytes.Buffer, maxLines int) {
	if maxLines <= 0 {
		return
	}
	data := buf.Bytes()
	count := bytes.Count(data, []byte{'\n'})
	if count <= maxLines {
		return
	}
	toSkip := count - maxLines
	idx := 0
	for skipped := 0; skipped < toSkip; {
		nl := bytes.IndexByte(data[idx:], '\n')
		if nl < 0 {
			return
		}
		idx += nl + 1
		skipped++
	}
	remaining := make([]byte, len(data)-idx)
	copy(remaining, data[idx:])
	buf.Reset()
	buf.Write(remaining)
}

// Ensure io.Writer interface is satisfied.
var _ io.Writer = (*logSink)(nil)
