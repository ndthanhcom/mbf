# Changelog

All notable changes to **MBF (Micro Bash Framework)** are documented in this file.

## [1.0.0] — 2026-11-19

First production release of MBF — a clean, modular, zero-bloat Bash 4+ framework for DevOps automation.

### Core Framework & Libraries (`framework.sh`, `lib/`)
- **`framework.sh`**: Zero-dependency module loader (`mbf::use`), `# mbf:requires` dependency resolution, `mbf::strict` (`set -Eeuo pipefail` + `ERR` trap, safe in exported scripts), 1-line `mbf::is_dryrun "[msg]"` yellow `[DRYRUN]` guard, `MBF_API_VERSION="1"`, `MBF_USER_PLUGINS_DIR` discovery, and XDG-cached monthly update checks (`~/.cache/mbf/version_check`).
- **`lib/log.sh`**: Structured logging to `stderr` by default (`MBF_LOG_STDERR=1`, opt-out via `0`), TTY auto-color detection, yellow `[DRYRUN]` badge + JSON `"level":"DRYRUN"`, `MBF_LOG_FORMAT=json`, `MBF_LOG_LEVEL` filtering, `MBF_LOG_CI=1` GitHub Actions annotations, `mbf::log::redact` secret masking, stack traces, and file sink.
- **`lib/args.sh`**: Declarative flags (with automatic `--no-<flag>` negation), key-value options, `mbf::args::require`, subcommand routing (`mbf::args::command` / `mbf::args::dispatch` / `mbf::args::reset`), `--` handling, and auto-generated `--help`.
- **`lib/exec.sh`**: Central command execution funnel `mbf::exec::run` (yellow `[DRYRUN] Would execute:` command previews & `MBF_EXEC_QUIET=1` quiet mode), `sudo`, `as_user`, `retry` (with `MBF_RETRY_BACKOFF=exp`), portable `timeout`, CI-aware `confirm`/`prompt`/`prompt_secret`, signal-safe `on_exit` (`EXIT`/`INT`/`TERM`), `tmpfile`/`tmpdir` (safely quoted), atomic `mkdir` locks (`BASHPID`), and dry-run-safe `step_run` checkpoints.
- **`lib/ssh.sh`**: Agentless SSH remote execution, `ControlMaster` multiplexing, `check`, `prompt` (with `'none'` password fallback), fail-fast `MBF_SSH_PASSWORD` (`NumberOfPasswordPrompts=1`, `StrictHostKeyChecking=accept-new`, one-shot `SSH_ASKPASS`), `run`, `run_bash`, `exec_script` (with `--self-remove` `0700` remote staging), `upload`, `download`, `sync`, and bounded-concurrency `run_many` (`MBF_SSH_MAX_JOBS`).
- **`lib/config.sh`**: Literal `awk` KV/directive/block config mutations with `.mbf.bak` backup/rollback, safe `mbf::config::load_env` (no `source`/`eval`), and Docker/K8s `*_FILE` `mbf::config::read_secret` with automatic log redaction.
- **`lib/net.sh`**: HTTP/REST client with custom `MBF_HTTP_HEADERS`, atomic SHA-256 verified downloads, TCP port & HTTP readiness polling, and DNS/IP helpers.
- **`lib/system.sh`**: Cross-environment detection (`linux`, `macos`, `gitbash`, `wsl`, `termux`), unified package/service/user/SSH/sudoers helpers, and validators.
- **`lib/template.sh`**: 3-tier `.tpl` resolver, `# @mbf-vars:` validation, and Bash 5.2-safe `{{VAR}}` rendering.
- **`lib/json.sh`** & **`lib/str.sh`**: Zero-dependency JSON builder/extractor, string `trim`/`slugify`, cryptographic `random`, `sha256`, and `hmac_sha256`.

### Built-in Operational Plugins (`plugins/`)
- **`ai`**: AI CLI (`claude`, `agy`, `gemini`, `codex`, `hermes`, `ollama`, `llm`) & OpenAI-compatible HTTP API (`MBF_AI_BASE_URL`) integration with pre-send secret redaction (POSIX ERE, macOS BSD `sed`-safe), context size capping, `MBF_AI_TIMEOUT`, `ask_json`, and safe human-in-the-loop `mbf::ai::run`.
- **`deploy`**: Capistrano / Deployer.php-style atomic zero-downtime release engine (`setup`, `lock`, `prepare`, `fetch_git`, `upload_release`, `shared`, `writable`, atomic `symlink`, `run`, `releases`, strictly-older `rollback`, `cleanup`, and interactive `login` inheriting active SSH credentials).
- **`notify`**, **`cron`**, **`backup`**: Lean operational plugins for alerting, tagged crontabs, and POSIX-safe verified backups.

### CLI, Tooling & Distribution (`bin/mbf`, `tools/`, CI/CD)
- **CLI**: `mbf init` (`--init`), `new [--plugin]`, `list`, `plugin <list|add|update|remove|run>`, `doctor`, `export`, `remote [--self-remove] [user@host] <script.sh>` (with interactive credential auto-prompt), `version [check|update|change|list]`, `test`, plus dynamic plugin CLIs (`ai`, `deploy` with `login`, `notify`) and live `bash`/`zsh` auto-completion.
- **Smart Exporter (`tools/exporter.sh`)**: Single-pass POSIX `awk` tree-shaker with Bash >= 4.3 version guard, recursive local `source` inlining, `mbf::init` support, and automatic built-in template bundling.
- **Hardening & Ergonomics**: Per-user `0700` `MBF_RUNTIME_DIR` defaults (log, lock, state, SSH mux), stdout GitHub Actions annotations (`MBF_LOG_CI=1`), `MBF_SSH_OPTS` in `ssh::upload`/`download`, `mbf::config::set_directive`, `mbf::config::ini_get`/`ini_set`, `--dry-run` `diff -u` config previews, `mbf::args::multi`, combined short flags (`-nv`), and `[env: VAR]` option bindings.
- **Diagnostics (`tools/doctor.sh`)**: Validates module headers, `# @mbf-api:` compatibility, `# mbf:requires`, templates, and export readiness.
- **Supply-Chain & CI/CD**: Pre-flight requirements checks (`Bash >= 4.3`, `git`, `awk`, `sed`, `grep`, `mktemp`) and pinned `install.sh --version <tag>`, automated GitHub Release workflow with `SHA256SUMS.txt` (`.github/workflows/release.yml`), reusable GitHub Action (`action.yml`), minimal Alpine `Dockerfile`, ShellCheck `-S warning`, 4-OS CI matrix (Ubuntu, macOS, Windows Git Bash, Alpine Bash 4.4), and Docker OpenSSH integration test.
