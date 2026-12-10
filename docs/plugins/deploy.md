# Plugin: `deploy`

> **Source**: `plugins/deploy.sh` | **Dependencies**: `log`, `exec`, `ssh`
> **Load**: `mbf::use deploy`

Capistrano / Deployer.php-style atomic zero-downtime release management over SSH.

---

## Remote Directory Layout

```text
/var/www/myapp/
├── current -> releases/20261119_162000   # Atomic symlink swap (`mv -Tf`)
├── releases/
│   ├── 20261118_100000/
│   └── 20261119_162000/
├── shared/                               # Persistent dirs & files across releases
│   ├── .env
│   └── var/log/
└── .dep/
    ├── deploy.lock/                      # Atomic mkdir concurrency lock
    └── releases.log                      # Deploy & rollback audit log
```

---

## Configuration Variables

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `MBF_DEPLOY_SHARED_DIRS` | `()` | Array of relative directory paths persisted in `shared/` |
| `MBF_DEPLOY_SHARED_FILES` | `()` | Array of relative file paths persisted in `shared/` |
| `MBF_DEPLOY_WRITABLE_DIRS` | `()` | Array of relative directory paths to `chmod` in new release |
| `MBF_DEPLOY_WRITABLE_MODE` | `0775` | Permissions applied by `mbf::deploy::writable` |
| `MBF_DEPLOY_KEEP_RELEASES` | `5` | Number of recent releases retained by `mbf::deploy::cleanup` |
| `MBF_DEPLOY_LOCK_TTL` | `0` | Optional stale-lock auto-reclaim age in seconds (`0` = disabled) |

---

## Function Reference

### `mbf::deploy::setup <host> <deploy_path>`
Idempotently creates `<deploy_path>/{releases,shared,.dep}` on `<host>`.

### `mbf::deploy::lock <host> <deploy_path> [deployer_info]`
Acquires an atomic remote `mkdir` lock at `.dep/deploy.lock`, records a unique per-holder owner token, and registers `mbf::deploy::unlock --token <token>` on shell exit via `mbf::exec::on_exit` so a late exit hook never deletes another deployer's lock. Automatically reclaims stale locks older than `MBF_DEPLOY_LOCK_TTL` seconds when configured.

### `mbf::deploy::unlock [--token <token>] <host> <deploy_path>`
Removes `.dep/deploy.lock` on `<host>`. When `--token <token>` is supplied, the lock is only removed if `.dep/deploy.lock/token` still matches `<token>`.

### `mbf::deploy::prepare <host> <deploy_path> [release_id]`
Creates `<deploy_path>/releases/<release_id>` (defaulting to UTC `YYYYMMDD_HHMMSS`) and prints the full `<release_path>` on stdout.

### `mbf::deploy::fetch_git <host> <release_path> <repo_url> [branch_or_tag]`
Populates `<release_path>` via shallow `git clone --depth 1 --branch <branch>`.

### `mbf::deploy::upload_release <host> <local_dir> <release_path> [extra_rsync_args...]`
Syncs a pre-built local CI artifact directory into `<release_path>` via `mbf::ssh::sync`.

### `mbf::deploy::shared <host> <deploy_path> <release_path>`
Symlinks all entries in `MBF_DEPLOY_SHARED_DIRS` and `MBF_DEPLOY_SHARED_FILES` from `shared/` into `<release_path>` (rejecting unsafe leading `/` or `..` traversal paths), seeding `shared/` from the release if a target does not yet exist.

### `mbf::deploy::writable <host> <release_path> [mode]`
Creates and applies `chmod -R <mode>` on all directories in `MBF_DEPLOY_WRITABLE_DIRS` (rejecting unsafe leading `/` or `..` traversal paths).

### `mbf::deploy::symlink <host> <deploy_path> <release_path>`
Atomically switches `<deploy_path>/current` to `<release_path>` (`ln -s` + `mv -Tf`, with `ln -sfn` fallback on BSD/macOS) and appends an entry to `.dep/releases.log`.

### `mbf::deploy::cleanup <host> <deploy_path> [keep_releases]`
Deletes old releases beyond `<keep_releases>` while **never** removing the currently active `current` target (even after a rollback).

### `mbf::deploy::rollback <host> <deploy_path> [target_release_id]`
Atomically switches `<deploy_path>/current` back to the previous older release (never rolling forward on consecutive rollbacks) — or directly to `[target_release_id]` when specified — logs the rollback in `.dep/releases.log`, and prints the restored release path.

### `mbf::deploy::releases <host> <deploy_path>`
Lists releases on `<host>` in reverse chronological order, marking the active release with `* <id> (current)`.

### `mbf::deploy::run <host> <release_or_deploy_path> <local_script.sh|remote_cmd> [args...]`
Executes a build/migration/hook script or command inside `<release_or_deploy_path>` (automatically entering `<path>/current` when `<path>` is the root `<deploy_path>`, and exporting `MBF_RELEASE_PATH` on the remote host):
- If `<local_script.sh>` exists locally (including scripts using `mbf::use` and 3rd-party plugins), it is automatically tree-shaken via `mbf::exporter::run` and streamed agentlessly over SSH.
- Otherwise, `<remote_cmd> [args...]` runs directly inside the remote release directory over SSH.

### `mbf::deploy::cli [--helper | <script.sh> | run | rollback | releases | login] [args...]`
Dynamic CLI entrypoint and live tab-completion provider for `mbf deploy` (automatically stripped by `mbf export` when unused in standalone scripts). In interactive terminals, `run`, `rollback`, `releases`, and `login` automatically check SSH connectivity and prompt for missing credentials (`mbf::ssh::prompt --verify`) when needed, while staying strictly fail-fast in CI / non-TTY shells:

```bash
# 1. Execute a local deployment script directly from the CLI
mbf deploy ./deploy_shop.sh --dry-run

# 2. Run a local MBF hook script or remote command inside /var/www/shop/current
mbf deploy run deploy@web-01.example.com /var/www/shop ./hooks/migrate.sh
mbf deploy run deploy@web-01.example.com /var/www/shop php artisan config:cache

# 3. Inspect remote releases or roll back instantly
mbf deploy releases deploy@web-01.example.com /var/www/shop
mbf deploy rollback deploy@web-01.example.com /var/www/shop

# 4. Log in right after `mbf deploy` — inherits active MBF_SSH_* credentials & ControlMaster session
mbf deploy login
mbf deploy login deploy@web-01.example.com /var/www/shop
```

### `mbf::deploy::login [user@host] [deploy_path]`
Opens an interactive SSH login shell on `[user@host]` (falling back to `MBF_SSH_HOST`, or prompting via `mbf::ssh::prompt` in interactive terminals). Logs what it is connecting to (host, optional port, active session reuse, and target path) before launching `ssh`.
- **Inherits active deployment credentials**: Run `mbf deploy login` right after `mbf deploy` (or after `mbf::ssh::open`) to automatically inherit your current `MBF_SSH_*` environment variables (`MBF_SSH_HOST`, `MBF_SSH_USER`, `MBF_SSH_PORT`, `MBF_SSH_KEY`, `MBF_SSH_PASSWORD`) and reuse any active `ControlMaster` SSH session without re-authenticating.
- When `[deploy_path]` is provided, allocates a TTY (`ssh -t`), automatically enters `<deploy_path>/current` (if present, otherwise `<deploy_path>`), and launches the remote login shell. Respects `MBF_DRYRUN=1`.

---

## Complete Example

```bash
#!/usr/bin/env bash
source "$(mbf --init)"
mbf::strict
mbf::use log args ssh deploy

HOST="deploy@web-01.example.com"
DEPLOY_PATH="/var/www/shop"
MBF_DEPLOY_SHARED_FILES=(".env")
MBF_DEPLOY_SHARED_DIRS=("var/log" "pub/media")
MBF_DEPLOY_WRITABLE_DIRS=("var/cache")

mbf::args::flag "n" "dry-run"  "MBF_DRYRUN"   "Preview deployment"
mbf::args::flag "r" "rollback" "OPT_ROLLBACK" "Roll back to previous release"
mbf::args::parse "$@" || exit 1

mbf::ssh::open "$HOST"
if [ "$OPT_ROLLBACK" == "1" ]; then
    mbf::deploy::rollback "$HOST" "$DEPLOY_PATH"
    exit 0
fi

mbf::deploy::setup "$HOST" "$DEPLOY_PATH"
mbf::deploy::lock  "$HOST" "$DEPLOY_PATH"
rel="$(mbf::deploy::prepare "$HOST" "$DEPLOY_PATH")"
mbf::deploy::fetch_git "$HOST" "$rel" "git@github.com:acme/shop.git" "main"
mbf::deploy::shared    "$HOST" "$DEPLOY_PATH" "$rel"
mbf::deploy::writable  "$HOST" "$rel"
mbf::deploy::run       "$HOST" "$rel" ./hooks/post_build.sh
mbf::deploy::symlink   "$HOST" "$DEPLOY_PATH" "$rel"
mbf::deploy::cleanup   "$HOST" "$DEPLOY_PATH" 5
```
