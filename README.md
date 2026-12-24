# ProcessManagerBar

macOS menu bar application for managing local development processes.

## Architecture

![Architecture](docs/architecture.svg)

## Installation

```sh
./build.sh
cp -R ProcessManagerBar.app /Applications/
```

The `process-manager` daemon and the `pmctl` CLI are bundled in `ProcessManagerBar.app/Contents/MacOS`, so nothing else has to be installed. To run them by name from a terminal, add the directory to `PATH`:

```sh
export PATH="$PATH:/Applications/ProcessManagerBar.app/Contents/MacOS"
```

When building from Xcode, run `make process-manager pmctl` first. Xcode copies the binaries from the root of the repository and doesn't build them.

## Configuration

Create a YAML configuration file (e.g., `process.yaml`) to define managed processes. See [process.example.yaml](process.example.yaml) for a sample that works as is.

### Format

```yaml
max_log_lines: 1000
processes:
  - name: http
    command: ["go", "run", "./cmd/server"]
    dir: /path/to/project
    log_file: ~/logs/server.log
    watch: true
```

### Top-level fields

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `processes` | list | Yes | Managed process definitions |
| `max_log_lines` | int | No | Maximum number of log lines retained in memory per tab (default: `1000`) |
| `server` | string | No | gRPC endpoint for [server mode](#server-mode) (`tcp://host:port` or `unix:///path/to/sock`) |
| `links` | list | No | Quick-launch links shown under the process list. Each entry has `name` and `url`. Clicking opens the URL in the default browser. |

### Process fields

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | Process identifier |
| `type` | string | No | `service` (default) for a long-running process, or `oneshot` for a command that runs to completion. See [Oneshot processes](#oneshot-processes). |
| `restart_on_failure` | bool | No | `oneshot` only. Run the command again two seconds after it fails, until it succeeds or is stopped (default: `false`, which leaves it failed). A `service` is always restarted on failure. |
| `command` | string[] | Yes | Command and arguments to execute |
| `dir` | string | Yes | Working directory |
| `log_file` | string | No | Log file path |
| `env_file` | string | No | Path to a dotenv file (`KEY=VALUE` lines) whose variables are added to the process environment |
| `watch` | bool | No | Auto-restart on file changes in `dir` (default: `false`) |
| `probe_ports` | int[] | No | TCP ports on `127.0.0.1` to probe periodically for liveness. While set, the process enters the `starting` state on launch and transitions to `running` once **all** listed ports accept a connection. If any port stops responding, the state flips back to `starting`. |

### Notes

- Leading `~` is expanded to the user's home directory in `dir`, `log_file`, `env_file`, and every `command` entry.
- `command` array supports `$DIR` variable, which is replaced with the `dir` value.
- `env_file` is a dotenv file with `KEY=VALUE` lines; blank lines and lines starting with `#` are ignored. Its variables are merged into the inherited environment, and values from the file win on conflict. `~` and `$DIR` are expanded, and a relative path is resolved against `dir`. Only the `process-manager` daemon applies `env_file`; the menu bar app ignores it when it spawns processes itself.
- When `watch` is enabled, changes in the working directory trigger a process restart. The following directories are ignored: `.git`, `node_modules`, `vendor`, `.build`, `__pycache__`, `.svn`, `.hg`.

### Oneshot processes

```yaml
processes:
  - name: migrate
    type: oneshot
    command: ["./migrate.sh"]
    dir: /path/to/project
  - name: wait-for-db
    type: oneshot
    restart_on_failure: true
    command: ["./wait-for-db.sh"]
    dir: /path/to/project
```

- A oneshot process runs only when you start it. It is not started when the configuration is loaded or by "全て起動".
- The menu bar app lists oneshot processes in their own section with the time of the last run. `pmctl status` shows it in the `LAST RUN` column.
- The time of the last run is saved per configuration file and survives restarts. The daemon keeps it in `~/Library/Application Support/ProcessManagerBar/`, and the menu bar app keeps it in its preferences when it runs processes itself, so the two modes don't share it.

### Example

```yaml
processes:
  - name: api-server
    command: ["bazel", "run", "//cmd/server", "--", "--config", "$DIR/debug.conf", "--log-encoding", "json"]
    dir: /Users/me/project
    env_file: .env
    watch: true

  - name: worker
    command: ["python", "worker.py"]
    dir: /Users/me/project/worker
    log_file: ~/logs/worker.log

links:
  - name: API
    url: http://localhost:8080
  - name: Admin
    url: http://localhost:8080/admin
```

## Server mode

In server mode, the `process-manager` daemon owns the processes and exposes a gRPC API. The menu bar app and the `pmctl` CLI act as clients. This is useful when you want processes to keep running independently of the menu bar app, or to control them from a terminal.

### Running the daemon

```sh
process-manager --conf process.yaml --listen tcp://127.0.0.1:9000
```

| Flag | Default | Description |
|------|---------|-------------|
| `--conf` | (required) | Path to the YAML configuration file |
| `--listen` | `tcp://127.0.0.1:9000` | Listen address (`tcp://host:port` or `unix:///path/to/sock`). When omitted, the `server` field in the config file is used if set. |

### Connecting from the menu bar app

Add a `server` field to the YAML loaded by the app. When set, the app connects to the daemon instead of spawning processes itself. The `processes` block can be omitted on the client side because the daemon owns the configuration.

```yaml
server: tcp://127.0.0.1:9000
```

`unix:///path/to/sock` is also accepted. Server mode in the menu bar app requires macOS 15.0 or later.

### Registering the daemon from the menu bar app

When the YAML loaded by the app has both `server` and `processes`, the menu shows "登録". It registers the bundled `process-manager` to launchd with that file, so the daemon starts immediately and at every login, and keeps running after the app quits. "解除" stops the daemon and removes the registration.

- The job is `~/Library/LaunchAgents/dev.f110.process-manager.plist`, the same one as `pmctl load` writes by default.
- The path of the configuration file and `PATH` of the login shell are saved at registration. Unregister and register again after changing them or moving the app.
- Stop the daemon started by hand before registering because both listen on the same address.

### pmctl

`pmctl` is a command-line client for the daemon.

```sh
pmctl status                 # list all processes
pmctl status <name>          # show one process
pmctl restart <name>         # restart a process, or run a oneshot process
pmctl logs <name>            # print captured logs
pmctl logs <name> -f         # follow logs (tail -f)
pmctl logs                   # print process-manager's own log
pmctl reload                 # reload the configuration file
```

Use `--server <addr>` to point at a non-default endpoint (defaults to `tcp://127.0.0.1:9000`).

#### `reload`

Re-reads the configuration file the daemon was started with and reconciles it against the running set:

- **Unchanged** entries keep running.
- **Changed** entries (any field of the process config differs) are stopped; the new definition is registered in stopped state.
- **Added** entries are registered in stopped state.
- **Removed** entries are stopped and unregistered.

Top-level fields (`max_log_lines`, `server`, `links`) are not re-applied; only the `processes` list is reconciled.
