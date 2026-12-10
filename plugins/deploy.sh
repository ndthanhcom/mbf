#!/usr/bin/env bash
# @mbf-module: deploy
# @mbf-api: 1
# mbf:requires log exec ssh
# ==============================================================================
# mbf plugin: deploy
# Capistrano / Deployer.php-style atomic zero-downtime release management over SSH
#
# Remote Directory Layout:
#   <deploy_path>/
#   ├── current -> releases/<release_id>   # Atomic symlink swap (`mv -Tf`)
#   ├── releases/<release_id>/             # Immutable timestamped releases
#   ├── shared/                            # Persistent shared dirs & files
#   └── .dep/
#       ├── deploy.lock/                   # Atomic mkdir concurrency lock
#       └── releases.log                   # Deployment & rollback history
#
# Configuration Variables:
#   MBF_DEPLOY_SHARED_DIRS    : Array of relative dir paths persisted in `shared/`
#   MBF_DEPLOY_SHARED_FILES   : Array of relative file paths persisted in `shared/`
#   MBF_DEPLOY_WRITABLE_DIRS  : Array of relative dir paths to chmod in new release
#   MBF_DEPLOY_WRITABLE_MODE  : Chmod mode for writable dirs (default: 0775)
#   MBF_DEPLOY_KEEP_RELEASES  : Number of releases to retain in cleanup (default: 5)
#   MBF_DEPLOY_LOCK_TTL       : Stale lock TTL in seconds; 0 disables auto-reclaim (default: 0)
# ==============================================================================

# mbf:state_start
MBF_DEPLOY_SHARED_DIRS=()
MBF_DEPLOY_SHARED_FILES=()
MBF_DEPLOY_WRITABLE_DIRS=()
MBF_DEPLOY_WRITABLE_MODE="${MBF_DEPLOY_WRITABLE_MODE:-0775}"
MBF_DEPLOY_KEEP_RELEASES="${MBF_DEPLOY_KEEP_RELEASES:-5}"
MBF_DEPLOY_LOCK_TTL="${MBF_DEPLOY_LOCK_TTL:-0}"
# mbf:state_end

# Initialize the remote deployment directory layout (`releases/`, `shared/`, `.dep/`)
# Usage: mbf::deploy::setup <host> <deploy_path>
function mbf::deploy::setup() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    if [ -z "$host" ] || [ -z "$deploy_path" ]; then
        mbf::log::error "mbf::deploy::setup: <host> and <deploy_path> are required"
        return 1
    fi

    mbf::ssh::run "$host" mkdir -p "${deploy_path}/releases" "${deploy_path}/shared" "${deploy_path}/.dep"
}

# Acquire an atomic remote deployment lock (auto-unlocks on shell exit via `on_exit`)
# Usage: mbf::deploy::lock <host> <deploy_path> [deployer_info]
function mbf::deploy::lock() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    local who="${3:-}"
    [ -n "$who" ] || who="${USER:-unknown}@$(hostname 2>/dev/null || echo local)"

    if [ -z "$host" ] || [ -z "$deploy_path" ]; then
        mbf::log::error "mbf::deploy::lock: <host> and <deploy_path> are required"
        return 1
    fi

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would acquire lock in ${deploy_path}/.dep/deploy.lock"
        return 0
    fi

    local token
    token="${BASHPID:-$$}_$(date -u +%s)_${RANDOM}"
    local ttl="${MBF_DEPLOY_LOCK_TTL:-0}"
    local lock_script='
set -eu
deploy_path="$1"
who="$2"
token="$3"
ttl="${4:-0}"
lock_dir="${deploy_path}/.dep/deploy.lock"
mkdir -p "${deploy_path}/.dep"
if ! mkdir "$lock_dir" 2>/dev/null; then
    reclaimed=0
    if [ "${ttl:-0}" -gt 0 ] 2>/dev/null && [ -r "${lock_dir}/ts" ]; then
        now_ts="$(date -u +%s)"
        lock_ts="$(cat "${lock_dir}/ts" 2>/dev/null || echo 0)"
        if [ "$lock_ts" -gt 0 ] 2>/dev/null && [ $((now_ts - lock_ts)) -ge "$ttl" ]; then
            rm -rf "$lock_dir"
            if mkdir "$lock_dir" 2>/dev/null; then
                reclaimed=1
            fi
        fi
    fi
    if [ "$reclaimed" -eq 0 ]; then
        holder="unknown"
        [ -r "${lock_dir}/info" ] && holder="$(cat "${lock_dir}/info")"
        printf "Deployment already locked by: %s\n" "$holder" >&2
        exit 1
    fi
fi
printf "%s (%s)\n" "$who" "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" > "${lock_dir}/info"
printf "%s\n" "$token" > "${lock_dir}/token"
printf "%s\n" "$(date -u +%s)" > "${lock_dir}/ts"
'
    mbf::ssh::run_bash "$host" "$lock_script" "$deploy_path" "$who" "$token" "$ttl" || return 1

    local q_host q_path q_token
    printf -v q_host '%q' "$host"
    printf -v q_path '%q' "$deploy_path"
    printf -v q_token '%q' "$token"
    mbf::exec::on_exit "mbf::deploy::unlock --token ${q_token} ${q_host} ${q_path}"
    return 0
}

# Release the remote deployment lock (pass `--token <tok>` to only release a matching owner lock)
# Usage: mbf::deploy::unlock [--token <token>] <host> <deploy_path>
function mbf::deploy::unlock() {
    local expected_token=""
    if [ "${1:-}" == "--token" ] && [ $# -ge 2 ]; then
        expected_token="$2"
        shift 2
    fi
    local host="${1:-}"
    local deploy_path="${2:-}"
    [ -n "$host" ] && [ -n "$deploy_path" ] || return 0
    mbf::is_dryrun && return 0

    if [ -n "$expected_token" ]; then
        local unlock_script='
set -eu
lock_dir="${1}/.dep/deploy.lock"
expected="$2"
[ -d "$lock_dir" ] || exit 0
if [ -r "${lock_dir}/token" ] && [ "$(cat "${lock_dir}/token")" = "$expected" ]; then
    rm -rf "$lock_dir"
fi
'
        mbf::ssh::run_bash "$host" "$unlock_script" "$deploy_path" "$expected_token" >/dev/null 2>&1 || true
    else
        mbf::ssh::run "$host" rm -rf "${deploy_path}/.dep/deploy.lock" >/dev/null 2>&1 || true
    fi
    return 0
}

# Create a new timestamped release directory and print its full path to stdout
# Usage: release_path="$(mbf::deploy::prepare <host> <deploy_path> [release_id])"
function mbf::deploy::prepare() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    local release_id="${3:-}"
    [ -n "$release_id" ] || release_id="$(date -u +'%Y%m%d_%H%M%S')"

    if [ -z "$host" ] || [ -z "$deploy_path" ]; then
        mbf::log::error "mbf::deploy::prepare: <host> and <deploy_path> are required"
        return 1
    fi

    local release_path="${deploy_path}/releases/${release_id}"
    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would prepare release directory ${release_path}" >&2
        printf '%s\n' "$release_path"
        return 0
    fi

    mbf::ssh::run "$host" mkdir -p "$release_path" || return 1
    printf '%s\n' "$release_path"
}

# Populate `<release_path>` on `<host>` via a shallow Git clone
# Usage: mbf::deploy::fetch_git <host> <release_path> <repo_url> [branch_or_tag]
function mbf::deploy::fetch_git() {
    local host="${1:-}"
    local release_path="${2:-}"
    local repo_url="${3:-}"
    local branch="${4:-main}"

    if [ -z "$host" ] || [ -z "$release_path" ] || [ -z "$repo_url" ]; then
        mbf::log::error "mbf::deploy::fetch_git: <host>, <release_path>, and <repo_url> are required"
        return 1
    fi

    mbf::ssh::run "$host" git clone --depth 1 --branch "$branch" "$repo_url" "$release_path"
}

# Populate `<release_path>` on `<host>` by syncing a pre-built local directory (CI artifact)
# Usage: mbf::deploy::upload_release <host> <local_dir> <release_path> [extra_rsync_args...]
function mbf::deploy::upload_release() {
    local host="${1:-}"
    local local_dir="${2:-}"
    local release_path="${3:-}"
    shift 3 2>/dev/null || true

    if [ -z "$host" ] || [ -z "$local_dir" ] || [ -z "$release_path" ]; then
        mbf::log::error "mbf::deploy::upload_release: <host>, <local_dir>, and <release_path> are required"
        return 1
    fi

    mbf::ssh::sync "$host" "$local_dir" "$release_path" "$@"
}

# Symlink `MBF_DEPLOY_SHARED_DIRS` and `MBF_DEPLOY_SHARED_FILES` from `shared/` into `<release_path>`
# Usage: mbf::deploy::shared <host> <deploy_path> <release_path>
function mbf::deploy::shared() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    local release_path="${3:-}"

    if [ -z "$host" ] || [ -z "$deploy_path" ] || [ -z "$release_path" ]; then
        mbf::log::error "mbf::deploy::shared: <host>, <deploy_path>, and <release_path> are required"
        return 1
    fi

    local dir_count="${#MBF_DEPLOY_SHARED_DIRS[@]}"
    local file_count="${#MBF_DEPLOY_SHARED_FILES[@]}"
    if [ "$dir_count" -eq 0 ] && [ "$file_count" -eq 0 ]; then
        return 0
    fi

    local rel_check
    for rel_check in ${MBF_DEPLOY_SHARED_DIRS[@]+"${MBF_DEPLOY_SHARED_DIRS[@]}"} ${MBF_DEPLOY_SHARED_FILES[@]+"${MBF_DEPLOY_SHARED_FILES[@]}"}; do
        [ -n "$rel_check" ] || continue
        if [[ "$rel_check" == /* ]] || [[ "/${rel_check}/" == *"/../"* ]]; then
            mbf::log::error "mbf::deploy::shared: unsafe relative path '${rel_check}' (must not start with '/' or contain '..')"
            return 1
        fi
    done

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would link ${dir_count} shared dir(s) and ${file_count} shared file(s) into ${release_path}"
        return 0
    fi

    local shared_script='
set -eu
deploy_path="$1"
release_path="$2"
dir_count="$3"
shift 3

i=0
while [ "$i" -lt "$dir_count" ]; do
    rel="$1"
    shift
    i=$((i + 1))
    [ -n "$rel" ] || continue
    shared_target="${deploy_path}/shared/${rel}"
    release_target="${release_path}/${rel}"
    if [ ! -d "$shared_target" ]; then
        mkdir -p "$shared_target"
        if [ -d "$release_target" ] && [ ! -L "$release_target" ]; then
            cp -R "${release_target}/." "$shared_target/" 2>/dev/null || true
        fi
    fi
    rm -rf "$release_target"
    mkdir -p "$(dirname "$release_target")"
    ln -s "$shared_target" "$release_target"
done

for rel in "$@"; do
    [ -n "$rel" ] || continue
    shared_target="${deploy_path}/shared/${rel}"
    release_target="${release_path}/${rel}"
    mkdir -p "$(dirname "$shared_target")"
    if [ ! -f "$shared_target" ]; then
        if [ -f "$release_target" ] && [ ! -L "$release_target" ]; then
            cp -p "$release_target" "$shared_target"
        else
            touch "$shared_target"
        fi
    fi
    rm -f "$release_target"
    mkdir -p "$(dirname "$release_target")"
    ln -s "$shared_target" "$release_target"
done
'
    mbf::ssh::run_bash "$host" "$shared_script" "$deploy_path" "$release_path" "$dir_count" \
        ${MBF_DEPLOY_SHARED_DIRS[@]+"${MBF_DEPLOY_SHARED_DIRS[@]}"} \
        ${MBF_DEPLOY_SHARED_FILES[@]+"${MBF_DEPLOY_SHARED_FILES[@]}"}
}

# Ensure `MBF_DEPLOY_WRITABLE_DIRS` exist and apply writable permissions in `<release_path>`
# Usage: mbf::deploy::writable <host> <release_path> [mode]
function mbf::deploy::writable() {
    local host="${1:-}"
    local release_path="${2:-}"
    local mode="${3:-${MBF_DEPLOY_WRITABLE_MODE:-0775}}"

    if [ -z "$host" ] || [ -z "$release_path" ]; then
        mbf::log::error "mbf::deploy::writable: <host> and <release_path> are required"
        return 1
    fi

    if [ "${#MBF_DEPLOY_WRITABLE_DIRS[@]}" -eq 0 ]; then
        return 0
    fi

    local rel_check
    for rel_check in "${MBF_DEPLOY_WRITABLE_DIRS[@]}"; do
        [ -n "$rel_check" ] || continue
        if [[ "$rel_check" == /* ]] || [[ "/${rel_check}/" == *"/../"* ]]; then
            mbf::log::error "mbf::deploy::writable: unsafe relative path '${rel_check}' (must not start with '/' or contain '..')"
            return 1
        fi
    done

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would chmod ${mode} on ${#MBF_DEPLOY_WRITABLE_DIRS[@]} writable dir(s)"
        return 0
    fi

    local writable_script='
set -eu
release_path="$1"
mode="$2"
shift 2
for rel in "$@"; do
    [ -n "$rel" ] || continue
    target="${release_path}/${rel}"
    mkdir -p "$target"
    chmod -R "$mode" "$target"
done
'
    mbf::ssh::run_bash "$host" "$writable_script" "$release_path" "$mode" "${MBF_DEPLOY_WRITABLE_DIRS[@]}"
}

# Atomically switch `<deploy_path>/current` symlink to `<release_path>` and log release metadata
# Uses `ln -s` + `mv -Tf` (POSIX `rename(2)`) when supported for zero-downtime swap.
# Usage: mbf::deploy::symlink <host> <deploy_path> <release_path>
function mbf::deploy::symlink() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    local release_path="${3:-}"

    if [ -z "$host" ] || [ -z "$deploy_path" ] || [ -z "$release_path" ]; then
        mbf::log::error "mbf::deploy::symlink: <host>, <deploy_path>, and <release_path> are required"
        return 1
    fi

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would atomically link ${deploy_path}/current -> ${release_path}"
        return 0
    fi

    local symlink_script='
set -eu
deploy_path="$1"
release_path="$2"
rel_id="$(basename "$release_path")"
tmp_link="${deploy_path}/.current.tmp.$$"

rm -rf "$tmp_link"
ln -s "$release_path" "$tmp_link"
if mv -Tf "$tmp_link" "${deploy_path}/current" 2>/dev/null; then
    :
else
    rm -rf "$tmp_link"
    if [ -d "${deploy_path}/current" ] && [ ! -L "${deploy_path}/current" ]; then
        rm -rf "${deploy_path}/current"
        ln -s "$release_path" "${deploy_path}/current"
    else
        ln -sfn "$release_path" "${deploy_path}/current"
    fi
fi

mkdir -p "${deploy_path}/.dep"
printf "%s\n" "$rel_id" > "${deploy_path}/.dep/current_release"
printf "%s deploy %s\n" "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$rel_id" >> "${deploy_path}/.dep/releases.log"
'
    mbf::ssh::run_bash "$host" "$symlink_script" "$deploy_path" "$release_path"
}

# Prune old releases beyond `<keep_releases>`, always protecting the active `current` target
# Usage: mbf::deploy::cleanup <host> <deploy_path> [keep_releases]
function mbf::deploy::cleanup() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    local keep="${3:-${MBF_DEPLOY_KEEP_RELEASES:-5}}"

    if [ -z "$host" ] || [ -z "$deploy_path" ]; then
        mbf::log::error "mbf::deploy::cleanup: <host> and <deploy_path> are required"
        return 1
    fi

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would keep latest ${keep} release(s) in ${deploy_path}/releases"
        return 0
    fi

    local cleanup_script='
set -eu
deploy_path="$1"
keep="$2"
releases_dir="${deploy_path}/releases"
[ -d "$releases_dir" ] || exit 0

active_id=""
if [ -L "${deploy_path}/current" ]; then
    active_target="$(readlink "${deploy_path}/current" 2>/dev/null || true)"
    [ -n "$active_target" ] && active_id="$(basename "$active_target")"
elif [ -r "${deploy_path}/.dep/current_release" ]; then
    active_id="$(cat "${deploy_path}/.dep/current_release" 2>/dev/null || true)"
fi

count=0
while IFS= read -r rel; do
    [ -n "$rel" ] && [ -d "${releases_dir}/${rel}" ] || continue
    count=$((count + 1))
    if [ "$count" -gt "$keep" ] && [ "$rel" != "$active_id" ]; then
        rm -rf "${releases_dir:?}/${rel}"
    fi
done < <(
    for _p in "$releases_dir"/*; do
        [ -d "$_p" ] && printf "%s\n" "${_p##*/}"
    done | LC_ALL=C sort -r
)
'
    mbf::ssh::run_bash "$host" "$cleanup_script" "$deploy_path" "$keep"
}

# Atomically roll back `<deploy_path>/current` to the previous release (or `<target_release_id>`)
# Usage: mbf::deploy::rollback <host> <deploy_path> [target_release_id]
function mbf::deploy::rollback() {
    local host="${1:-}"
    local deploy_path="${2:-}"
    local target_id="${3:-}"

    if [ -z "$host" ] || [ -z "$deploy_path" ]; then
        mbf::log::error "mbf::deploy::rollback: <host> and <deploy_path> are required"
        return 1
    fi

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would roll back ${deploy_path}/current${target_id:+ to ${target_id}}"
        return 0
    fi

    local rollback_script='
set -eu
deploy_path="$1"
target_id="${2:-}"
releases_dir="${deploy_path}/releases"

active_id=""
if [ -L "${deploy_path}/current" ]; then
    active_target="$(readlink "${deploy_path}/current" 2>/dev/null || true)"
    [ -n "$active_target" ] && active_id="$(basename "$active_target")"
elif [ -r "${deploy_path}/.dep/current_release" ]; then
    active_id="$(cat "${deploy_path}/.dep/current_release" 2>/dev/null || true)"
fi

if [ -z "$target_id" ]; then
    seen_active=0
    [ -z "$active_id" ] && seen_active=1
    while IFS= read -r rel; do
        [ -n "$rel" ] && [ -d "${releases_dir}/${rel}" ] || continue
        if [ "$rel" == "$active_id" ]; then
            seen_active=1
            continue
        fi
        if [ "$seen_active" -eq 1 ]; then
            target_id="$rel"
            break
        fi
    done < <(
        for _p in "$releases_dir"/*; do
            [ -d "$_p" ] && printf "%s\n" "${_p##*/}"
        done | LC_ALL=C sort -r
    )
fi

if [ -z "$target_id" ] || [ ! -d "${releases_dir}/${target_id}" ]; then
    printf "No previous release available to roll back to in %s\n" "$releases_dir" >&2
    exit 1
fi

target_path="${releases_dir}/${target_id}"
tmp_link="${deploy_path}/.current.tmp.$$"
rm -rf "$tmp_link"
ln -s "$target_path" "$tmp_link"
if mv -Tf "$tmp_link" "${deploy_path}/current" 2>/dev/null; then
    :
else
    rm -rf "$tmp_link"
    if [ -d "${deploy_path}/current" ] && [ ! -L "${deploy_path}/current" ]; then
        rm -rf "${deploy_path}/current"
        ln -s "$target_path" "${deploy_path}/current"
    else
        ln -sfn "$target_path" "${deploy_path}/current"
    fi
fi

mkdir -p "${deploy_path}/.dep"
printf "%s\n" "$target_id" > "${deploy_path}/.dep/current_release"
printf "%s rollback %s\n" "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$target_id" >> "${deploy_path}/.dep/releases.log"
printf "%s\n" "$target_path"
'
    mbf::ssh::run_bash "$host" "$rollback_script" "$deploy_path" "$target_id"
}

# List available releases on `<host>`, marking the currently active release with `*`
# Usage: mbf::deploy::releases <host> <deploy_path>
function mbf::deploy::releases() {
    local host="${1:-}"
    local deploy_path="${2:-}"

    if [ -z "$host" ] || [ -z "$deploy_path" ]; then
        mbf::log::error "mbf::deploy::releases: <host> and <deploy_path> are required"
        return 1
    fi

    local list_script='
set -eu
deploy_path="$1"
releases_dir="${deploy_path}/releases"
[ -d "$releases_dir" ] || exit 0

active_id=""
if [ -L "${deploy_path}/current" ]; then
    active_target="$(readlink "${deploy_path}/current" 2>/dev/null || true)"
    [ -n "$active_target" ] && active_id="$(basename "$active_target")"
elif [ -r "${deploy_path}/.dep/current_release" ]; then
    active_id="$(cat "${deploy_path}/.dep/current_release" 2>/dev/null || true)"
fi

while IFS= read -r rel; do
    [ -n "$rel" ] && [ -d "${releases_dir}/${rel}" ] || continue
    if [ "$rel" == "$active_id" ]; then
        printf "* %s (current)\n" "$rel"
    else
        printf "  %s\n" "$rel"
    fi
done < <(
    for _p in "$releases_dir"/*; do
        [ -d "$_p" ] && printf "%s\n" "${_p##*/}"
    done | LC_ALL=C sort -r
)
'
    mbf::ssh::run_bash "$host" "$list_script" "$deploy_path"
}

# Execute a local MBF/Bash script (auto-exported agentlessly) or remote command inside
# `<target_path>` (`<target_path>/current` when present, otherwise `<target_path>`) on `<host>`.
# Exports `MBF_RELEASE_PATH` on the remote host to the active working directory.
# Usage: mbf::deploy::run <host> <release_or_deploy_path> <local_script.sh|remote_cmd> [args...]
function mbf::deploy::run() {
    local host="${1:-}"
    local target_path="${2:-}"
    local cmd_or_script="${3:-}"
    shift 3 2>/dev/null || true

    if [ -z "$host" ] || [ -z "$target_path" ] || [ -z "$cmd_or_script" ]; then
        mbf::log::error "mbf::deploy::run: <host>, <path>, and <script.sh|command> are required"
        return 1
    fi

    if [ -f "$cmd_or_script" ]; then
        if mbf::is_dryrun; then
            mbf::log::info "[DRYRUN] [deploy:${host}] Would export and run local script '${cmd_or_script}' in ${target_path}"
            return 0
        fi
        local payload_src="$cmd_or_script"
        if grep -qE 'mbf[[:space:]]+--init|mbf[[:space:]]+init|framework\.sh|mbf::use' "$cmd_or_script" 2>/dev/null; then
            if ! declare -F mbf::exporter::run >/dev/null 2>&1 && [ -f "${MBF_HOME:-}/tools/exporter.sh" ]; then
                # shellcheck disable=SC1091
                source "${MBF_HOME}/tools/exporter.sh"
            fi
            if declare -F mbf::exporter::run >/dev/null 2>&1; then
                local tmp_exp
                mbf::exec::tmpfile tmp_exp || return 1
                mbf::exporter::run "$cmd_or_script" -o "$tmp_exp" || return 1
                payload_src="$tmp_exp"
            fi
        fi

        local wrapped q_target first_line=""
        mbf::exec::tmpfile wrapped || return 1
        printf -v q_target '%q' "$target_path"
        {
            IFS= read -r first_line < "$payload_src" || true
            if [[ "$first_line" == "#!"* ]]; then
                printf '%s\n' "$first_line"
            else
                printf '%s\n' '#!/usr/bin/env bash'
            fi
            printf '_mbf_dp=%s\n' "$q_target"
            printf '_mbf_dp="${_mbf_dp%%/}"\n'
            printf '[ -d "${_mbf_dp}/current" ] && _mbf_dp="${_mbf_dp}/current"\n'
            printf 'cd "$_mbf_dp" || exit 1\n'
            printf 'export MBF_RELEASE_PATH="$_mbf_dp"\n'
            printf 'unset _mbf_dp\n'
            if [[ "$first_line" == "#!"* ]]; then
                tail -n +2 "$payload_src"
            else
                cat "$payload_src"
            fi
        } > "$wrapped"
        mbf::ssh::exec_script "$host" "$wrapped" "$@"
        return $?
    fi

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would run in ${target_path}: ${cmd_or_script}${*:+ $*}"
        return 0
    fi

    local remote_runner='
set -eu
target_path="${1%/}"
shift
if [ -d "${target_path}/current" ]; then
    target_path="${target_path}/current"
fi
cd "$target_path"
export MBF_RELEASE_PATH="$target_path"
"$@"
'
    mbf::ssh::run_bash "$host" "$remote_runner" "$target_path" "$cmd_or_script" "$@"
}

# Open an interactive SSH login shell on `<host>` (optionally entering `<deploy_path>/current`).
# Inherits active `MBF_SSH_*` credentials and reuses any open `ControlMaster` session
# (e.g. when run after `mbf deploy` or `mbf::ssh::open`).
# Usage: mbf::deploy::login [user@host] [deploy_path]
function mbf::deploy::login() {
    local raw_host="${1:-}"
    local deploy_path="${2:-}"
    local host="" prompted=0

    if [ -z "$raw_host" ] && [ -z "${MBF_SSH_HOST:-}" ] && _mbf_ssh_is_tty; then
        mbf::ssh::prompt --verify || return 1
        prompted=1
    fi
    if ! host="$(_mbf_ssh_target "$raw_host")"; then
        mbf::log::error "mbf::deploy::login: host is required (pass <user@host> or set MBF_SSH_HOST)"
        return 1
    fi

    if mbf::is_dryrun; then
        mbf::log::info "[DRYRUN] [deploy:${host}] Would open interactive SSH shell${deploy_path:+ in ${deploy_path}}"
        return 0
    fi

    if [ "$prompted" -eq 0 ]; then
        _mbf_ssh_ensure_interactive "$host" || return 1
        host="$(_mbf_ssh_target "$raw_host")"
    fi

    local -a _MBF_SSH_ARGS=()
    _mbf_ssh_build_opts "$host" "interactive"

    local conn_note="" mux_path
    mux_path="$(_mbf_ssh_mux_path "$host")"
    [ -n "${MBF_SSH_PORT:-}" ] && conn_note=" (port ${MBF_SSH_PORT})"
    [ -S "$mux_path" ] && conn_note="${conn_note} (reusing active SSH session)"

    if [ -n "$deploy_path" ]; then
        mbf::log::info "[deploy:${host}] Opening interactive SSH shell${conn_note} in ${deploy_path}..."
        local q_path
        printf -v q_path '%q' "${deploy_path%/}"
        local remote_cmd="_mbf_dp=${q_path}; [ -d \"\${_mbf_dp}/current\" ] && _mbf_dp=\"\${_mbf_dp}/current\"; cd \"\$_mbf_dp\" 2>/dev/null || cd ${q_path} 2>/dev/null || true; exec \"\${SHELL:-/bin/bash}\" -l"
        _mbf_ssh_exec ssh -t "${_MBF_SSH_ARGS[@]}" "$host" "$remote_cmd"
    else
        mbf::log::info "[deploy:${host}] Opening interactive SSH shell${conn_note}..."
        _mbf_ssh_exec ssh "${_MBF_SSH_ARGS[@]}" "$host"
    fi
}

# CLI entrypoint for `mbf deploy` (invoked dynamically by `bin/mbf`; `--helper` prints essential CLI commands)
# Usage: mbf::deploy::cli [--helper | <script.sh> | run | rollback | releases | login] [args...]
function mbf::deploy::cli() {
    local sub="${1:-}"
    shift 1 2>/dev/null || true

    case "$sub" in
        ""|--helper)
            printf '  %-43s %s\n' \
                'mbf deploy <script.sh> [args...]' "Execute a local MBF deployment script" \
                'mbf deploy run <host> <path> <cmd|file.sh>' "Run a script or command in remote release over SSH" \
                'mbf deploy rollback <host> <path> [id]' "Roll back current symlink to previous or target release" \
                'mbf deploy releases <host> <path>' "List deployed releases and active current target" \
                'mbf deploy login [user@host] [path]' "Open an interactive SSH shell (optionally in path)"
            ;;
        --complete)
            local cword="${1:-2}"
            shift 1 2>/dev/null || true
            local -a words=("$@")
            local cur="${words[$cword]:-}"
            local action="${words[2]:-}"
            if [ "$cword" -eq 2 ]; then
                compgen -W "run rollback releases login" -- "$cur"
                compgen -f -X '!*.sh' -- "$cur"
            elif [ "$cword" -eq 3 ] && [[ "$action" =~ ^(run|rollback|releases|login)$ ]]; then
                if [ -r "${HOME:-}/.ssh/config" ]; then
                    local hosts
                    hosts="$(awk '/^[[:space:]]*Host[[:space:]]+/ {for(i=2;i<=NF;i++) if($i !~ /[*?]/) print $i}' "${HOME}/.ssh/config" 2>/dev/null)"
                    compgen -W "$hosts" -- "$cur"
                fi
            elif [ "$cword" -eq 5 ] && [ "$action" == "run" ]; then
                compgen -f -X '!*.sh' -- "$cur"
            fi
            ;;
        run)
            [ -n "${1:-}" ] && { _mbf_ssh_ensure_interactive "$1" || return 1; }
            mbf::deploy::run "$@"
            ;;
        rollback)
            [ -n "${1:-}" ] && { _mbf_ssh_ensure_interactive "$1" || return 1; }
            mbf::deploy::rollback "$@"
            ;;
        releases)
            [ -n "${1:-}" ] && { _mbf_ssh_ensure_interactive "$1" || return 1; }
            mbf::deploy::releases "$@"
            ;;
        login)    mbf::deploy::login "$@" ;;
        *)
            if [ -f "$sub" ]; then
                bash "$sub" "$@"
                return $?
            fi
            mbf::log::error "Unknown command or missing script: mbf deploy ${sub}"
            mbf::deploy::cli --helper >&2
            return 1
            ;;
    esac
}
