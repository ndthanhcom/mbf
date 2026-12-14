# Core Library: `ssh`

> **Source**: `lib/ssh.sh` | **Dependencies**: `log`, `exec`
> **Load**: `mbf::use ssh`

Agentless SSH remote execution, `ControlMaster` connection multiplexing, file upload/sync, multi-host execution, and on-the-fly tree-shaken script streaming (`mbf::ssh::exec_script`).

---

## Configuration Environment Variables

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `MBF_SSH_HOST` | *(empty)* | Default target host when omitted (optional) |
| `MBF_SSH_USER` | *(empty)* | Default SSH username (applied when `<host>` has no `user@`) |
| `MBF_SSH_PASSWORD` | *(empty)* | Opt-in SSH password (auto-redacted; uses `sshpass -e` or one-shot `SSH_ASKPASS`, never `argv`; sets `NumberOfPasswordPrompts=1` and `StrictHostKeyChecking=accept-new` unless overridden in `MBF_SSH_OPTS`) |
| `MBF_SSH_PORT` | *(empty)* | Custom SSH port (`-p` / `-P`) |
| `MBF_SSH_KEY` | *(empty)* | Path to SSH private key (`-i`) |
| `MBF_SSH_TIMEOUT` | `10` | `ConnectTimeout` in seconds |
| `MBF_SSH_OPTS` | *(empty)* | Extra space-separated SSH/SCP options (honored by `run`, `upload`, `download`, `sync`) |
| `MBF_SSH_MUX_DIR` | `$MBF_RUNTIME_DIR/ssh-mux` | Per-user `0700` directory for `ControlMaster` Unix sockets |
| `MBF_SSH_CONTROL_PERSIST` | `60` | Seconds to keep idle multiplexed socket alive |
| `MBF_SSH_PARALLEL` | `0` | Set to `1` to run `mbf::ssh::run_many` concurrently |
| `MBF_SSH_MAX_JOBS` | `10` | Maximum concurrent jobs when `MBF_SSH_PARALLEL=1` (`0` = unlimited) |
| `MBF_SSH_SELF_REMOVE` | `0` | Set to `1` to stage `exec_script` as a `0700` remote temp file that deletes itself on exit/error |

---

## Function Reference

### `mbf::ssh::check [user@host]`
Pre-flight SSH connectivity and authentication check (`ssh ... true`). Uses `MBF_SSH_HOST` / `MBF_SSH_USER` when `<host>` is omitted or bare, respects `MBF_DRYRUN=1`, and logs actionable diagnostics on failure.

```bash
export MBF_SSH_USER="deploy"
mbf::ssh::check "web-01.example.com" || mbf::die "Cannot reach web-01"
```

### `mbf::ssh::prompt [--verify]`
Interactively prompts (on `stderr`) only for missing SSH settings (`MBF_SSH_HOST`, `MBF_SSH_USER`, `MBF_SSH_PORT`, `MBF_SSH_KEY`, or hidden `MBF_SSH_PASSWORD` with automatic `mbf::log::redact` if no key is provided).
- If `~/.ssh/id_ed25519` exists, pressing Enter selects it; type `none` (or `-`) to skip key auth and enter a password instead.
- If `MBF_SSH_HOST` is pre-populated as `user@host`, both host and username are extracted automatically without re-prompting.
- **CI / non-TTY safe**: fails fast if `CI=1` or `[ ! -t 0 ]` and `MBF_SSH_HOST` is unset.
- Pass `--verify` to immediately run `mbf::ssh::check` after collecting credentials.

```bash
mbf::ssh::prompt --verify || exit 1
mbf::ssh::open "$MBF_SSH_HOST"
mbf::ssh::run "$MBF_SSH_HOST" uptime
```

### `mbf::ssh::open [user@host]`
Opens a persistent multiplexed SSH connection (`ControlMaster=yes`) for `<host>` and automatically registers `mbf::ssh::close` on shell exit. Subsequent `run`, `run_bash`, `exec_script`, `upload`, and `sync` calls reuse the single TCP session.

```bash
mbf::ssh::open "deploy@web-01.example.com"
```

### `mbf::ssh::close <user@host>`
Explicitly closes an active multiplexed SSH connection and removes its socket file.

```bash
mbf::ssh::close "deploy@web-01.example.com"
```

### `mbf::ssh::run <user@host> <cmd> [args...]`
Safely shell-quotes every argument (`printf '%q'`) and executes `<cmd>` on `<host>`. Respects `MBF_DRYRUN=1`.

```bash
mbf::ssh::run "deploy@web-01.example.com" sudo systemctl reload nginx
```

### `mbf::ssh::run_bash <user@host> "<bash_code>" [args...]`
Streams a multi-line Bash snippet over `stdin` to `bash -s -- [args...]` on `<host>`, avoiding nested-quote escaping issues.

```bash
mbf::ssh::run_bash "deploy@web-01.example.com" '
set -eu
cd "$1"
git rev-parse --short HEAD
' "/var/www/app/current"
```

### `mbf::ssh::exec_script [--self-remove] <user@host> <local_script.sh> [args...]`
Exports a local MBF script into a tree-shaken standalone `.sh` file (via `mbf export`) and runs it on `<host>`—so **the remote server needs zero `mbf` installation**. Plain Bash scripts are streamed directly.

- **Default**: Streams over SSH stdin (`bash -s`), leaving zero files on disk on the remote server.
- **`--self-remove`** (or `MBF_SSH_SELF_REMOVE=1`): Stages the exported script to a `0700` remote temp file with an injected `EXIT` self-removal trap (`trap 'rm -f -- "${BASH_SOURCE[0]:-$0}"' EXIT`), executes it with a clean stdin (`</dev/null`) and real `$0`/`BASH_SOURCE[0]`, and removes itself immediately on completion or failure.

```bash
mbf::ssh::exec_script "deploy@web-01.example.com" "./scripts/healthcheck.sh" --port 8080
mbf::ssh::exec_script --self-remove "deploy@web-01.example.com" "./scripts/bootstrap.sh"
```

Also available directly from the CLI (in interactive terminals, omitting `[user@host]` or failing the initial SSH check automatically triggers `mbf::ssh::prompt --verify`; in CI / non-TTY shells, `mbf remote` stays strictly fail-fast):
```bash
mbf remote deploy@web-01.example.com ./scripts/healthcheck.sh -- --port 8080
mbf remote --self-remove deploy@web-01.example.com ./scripts/bootstrap.sh
mbf remote ./scripts/healthcheck.sh   # uses MBF_SSH_HOST or prompts interactively
```

### `mbf::ssh::upload <user@host> <local_path> <remote_path>`
Uploads a local file or directory to `<host>:<remote_path>` via `scp` using the configured port, key, and multiplexed socket.

```bash
mbf::ssh::upload "deploy@web-01.example.com" "./dist/app.env" "/var/www/app/shared/.env"
```

### `mbf::ssh::download [-r] <user@host> <remote_path> <local_path>`
Downloads a remote file (or directory with `-r`) from `<host>:<remote_path>` to `<local_path>` via `scp` using the configured port, key, and multiplexed socket.

```bash
mbf::ssh::download "deploy@web-01.example.com" "/tmp/audit.json" "./reports/web-01.json"
```

### `mbf::ssh::sync <user@host> <local_dir> <remote_dir> [extra_rsync_args...]`
Synchronizes `<local_dir>/` to `<host>:<remote_dir>/` via `rsync -az --delete` over the configured SSH transport.

```bash
mbf::ssh::sync "deploy@web-01.example.com" "./build" "/var/www/app/releases/20261119" --exclude=".git"
```

### `mbf::ssh::run_many <hosts_csv_or_space> <cmd> [args...]`
Executes `<cmd>` across multiple hosts (comma- or space-separated), prefixing every output line with `[host]`. Set `MBF_SSH_PARALLEL=1` for concurrent execution, bounded by `MBF_SSH_MAX_JOBS` (default: `10`; `0` = unlimited).

```bash
MBF_SSH_PARALLEL=1 mbf::ssh::run_many "deploy@web-01,deploy@web-02" uptime
```
