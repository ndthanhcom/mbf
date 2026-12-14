#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test_helper.sh"
source "${MBF_HOME}/framework.sh"
mbf::use deploy ssh exec

# Local-passthrough `ssh` mock: executes the remote command locally against temp dirs
# so we test real release layout, locks, shared symlinks, atomic swap, rollback & cleanup.
function _install_deploy_ssh_stub() {
    cat <<EOF > "${MBF_MOCK_BIN}/ssh"
#!/usr/bin/env bash
printf 'ssh %s\n' "\$*" >> "${MBF_MOCK_LOG}"
last="\${!#}"
bash -c "\$last"
EOF
    chmod +x "${MBF_MOCK_BIN}/ssh"
}

function test_deploy_full_lifecycle_shared_symlink_rollback_and_cleanup() {
    local work_dir deploy_path
    mbf::exec::tmpdir work_dir
    deploy_path="${work_dir}/app"

    _install_deploy_ssh_stub

    # 1. Setup & Lock (including concurrent lock rejection)
    mbf::deploy::setup "deploy@web-01" "$deploy_path"
    assert_eq "yes" "$([ -d "${deploy_path}/releases" ] && echo yes || echo no)"
    assert_eq "yes" "$([ -d "${deploy_path}/shared" ] && echo yes || echo no)"

    mbf::deploy::lock "deploy@web-01" "$deploy_path" "ci-bot@runner"
    local lock_rc=0
    mbf::deploy::lock "deploy@web-01" "$deploy_path" "other-user" >/dev/null 2>&1 || lock_rc=$?
    assert_eq "1" "$lock_rc" "Second concurrent deploy lock must fail"
    mbf::deploy::unlock "deploy@web-01" "$deploy_path"

    # 2. Configure shared files/dirs & writable dirs
    MBF_DEPLOY_SHARED_DIRS=("var/log")
    MBF_DEPLOY_SHARED_FILES=(".env")
    MBF_DEPLOY_WRITABLE_DIRS=("var/cache")

    # Release 1
    local rel1
    rel1="$(mbf::deploy::prepare "deploy@web-01" "$deploy_path" "20261119_100000")"
    assert_eq "${deploy_path}/releases/20261119_100000" "$rel1"
    printf 'v1\n' > "${rel1}/VERSION"
    printf 'DB_HOST=prod-db\n' > "${rel1}/.env"

    mbf::deploy::shared   "deploy@web-01" "$deploy_path" "$rel1"
    mbf::deploy::writable "deploy@web-01" "$rel1"
    mbf::deploy::symlink  "deploy@web-01" "$deploy_path" "$rel1"

    assert_file_exists "${deploy_path}/shared/.env"
    assert_eq "DB_HOST=prod-db" "$(cat "${deploy_path}/current/.env")"
    assert_eq "v1" "$(cat "${deploy_path}/current/VERSION")"
    assert_eq "yes" "$([ -d "${rel1}/var/cache" ] && echo yes || echo no)"

    # Release 2 (shared .env persists from shared/, even if release 2 has no .env)
    local rel2
    rel2="$(mbf::deploy::prepare "deploy@web-01" "$deploy_path" "20261119_110000")"
    printf 'v2\n' > "${rel2}/VERSION"
    mbf::deploy::shared  "deploy@web-01" "$deploy_path" "$rel2"
    mbf::deploy::symlink "deploy@web-01" "$deploy_path" "$rel2"
    assert_eq "v2" "$(cat "${deploy_path}/current/VERSION")"
    assert_eq "DB_HOST=prod-db" "$(cat "${deploy_path}/current/.env")"

    # Release 3
    local rel3
    rel3="$(mbf::deploy::prepare "deploy@web-01" "$deploy_path" "20261119_120000")"
    printf 'v3\n' > "${rel3}/VERSION"
    mbf::deploy::symlink "deploy@web-01" "$deploy_path" "$rel3"
    assert_eq "v3" "$(cat "${deploy_path}/current/VERSION")"

    # Releases list marks active release
    local rel_list
    rel_list="$(mbf::deploy::releases "deploy@web-01" "$deploy_path")"
    assert_contains "$rel_list" "* 20261119_120000 (current)"
    assert_contains "$rel_list" "  20261119_110000"

    # Rollback to previous release (v2)
    local rb_target
    rb_target="$(mbf::deploy::rollback "deploy@web-01" "$deploy_path")"
    assert_eq "$rel2" "$rb_target"
    assert_eq "v2" "$(cat "${deploy_path}/current/VERSION")"

    # Second rollback MUST step back to v1 (never roll forward back to v3!)
    local rb_target2
    rb_target2="$(mbf::deploy::rollback "deploy@web-01" "$deploy_path")"
    assert_eq "$rel1" "$rb_target2"
    assert_eq "v1" "$(cat "${deploy_path}/current/VERSION")"

    # Third rollback at oldest release (v1) must fail cleanly rather than rolling forward
    local rb_rc=0
    mbf::deploy::rollback "deploy@web-01" "$deploy_path" >/dev/null 2>&1 || rb_rc=$?
    assert_eq "1" "$rb_rc" "Rollback at oldest release must fail instead of rolling forward"

    # Explicit target_id rollback can jump directly to v2
    assert_eq "$rel2" "$(mbf::deploy::rollback "deploy@web-01" "$deploy_path" "20261119_110000")"
    assert_eq "v2" "$(cat "${deploy_path}/current/VERSION")"

    # Cleanup keep=1 must delete oldest (v1), keep newest (v3), AND protect active rolled-back (v2)!
    mbf::deploy::cleanup "deploy@web-01" "$deploy_path" 1
    assert_eq "no"  "$([ -d "$rel1" ] && echo yes || echo no)" "Oldest release should be pruned"
    assert_eq "yes" "$([ -d "$rel2" ] && echo yes || echo no)" "Active rolled-back release MUST be protected"
    assert_eq "yes" "$([ -d "$rel3" ] && echo yes || echo no)" "Latest release within keep count should remain"
}

function test_deploy_run_script_in_script_and_from_cli() {
    local work_dir deploy_path hook_script cli_deploy_script
    mbf::exec::tmpdir work_dir
    deploy_path="${work_dir}/webapp"
    hook_script="${work_dir}/post_build_hook.sh"
    cli_deploy_script="${work_dir}/my_deploy.sh"

    cat <<'EOF' > "${MBF_MOCK_BIN}/ssh"
#!/usr/bin/env bash
printf 'ssh %s\n' "$*" >> "${MBF_MOCK_LOG}"
last="${!#}"
bash -c "$last"
EOF
    chmod +x "${MBF_MOCK_BIN}/ssh"

    cat <<'EOF' > "$hook_script"
#!/usr/bin/env bash
source "$(mbf --init)"
mbf::use str
slug="$(mbf::str::slugify "${1:-Prod Hook}")"
printf '%s|%s\n' "$slug" "${MBF_RELEASE_PATH:-unset}" > HOOK_RESULT.txt
EOF

    mbf::deploy::setup "deploy@web-01" "$deploy_path"
    local rel
    rel="$(mbf::deploy::prepare "deploy@web-01" "$deploy_path" "20261129_100000")"
    mbf::deploy::run "deploy@web-01" "$rel" "$hook_script" "Warm Cache V1"
    mbf::deploy::run "deploy@web-01" "$rel" sh -c 'printf "CMD_OK\n" > CMD_RESULT.txt'
    mbf::deploy::symlink "deploy@web-01" "$deploy_path" "$rel"

    assert_eq "warm-cache-v1|${rel}" "$(cat "${rel}/HOOK_RESULT.txt")"
    assert_eq "CMD_OK" "$(cat "${rel}/CMD_RESULT.txt")"

    bash "${MBF_HOME}/bin/mbf" deploy run "deploy@web-01" "$deploy_path" "$hook_script" "CLI Migration"
    assert_eq "cli-migration|${deploy_path}/current" "$(cat "${deploy_path}/current/HOOK_RESULT.txt")"

    cat <<'EOF' > "$cli_deploy_script"
#!/usr/bin/env bash
printf 'LOCAL_DEPLOY_SCRIPT_RAN:%s\n' "${1:-ok}"
EOF
    chmod +x "$cli_deploy_script"
    assert_eq "LOCAL_DEPLOY_SCRIPT_RAN:--dry-run" "$(bash "${MBF_HOME}/bin/mbf" deploy "$cli_deploy_script" --dry-run)"
    assert_contains "$(bash "${MBF_HOME}/bin/mbf" deploy releases "deploy@web-01" "$deploy_path")" "* 20261129_100000 (current)"

    # 4. Security: reject path traversal or absolute paths in MBF_DEPLOY_SHARED_DIRS & MBF_DEPLOY_WRITABLE_DIRS
    MBF_DEPLOY_SHARED_DIRS=("../escape")
    local bad_shared_rc=0
    mbf::deploy::shared "deploy@web-01" "$deploy_path" "$rel" >/dev/null 2>&1 || bad_shared_rc=$?
    assert_eq "1" "$bad_shared_rc" "mbf::deploy::shared must reject '..' traversal paths"
    MBF_DEPLOY_SHARED_DIRS=()

    MBF_DEPLOY_WRITABLE_DIRS=("../escape")
    local bad_writable_rc=0
    mbf::deploy::writable "deploy@web-01" "$deploy_path" "$rel" >/dev/null 2>&1 || bad_writable_rc=$?
    assert_eq "1" "$bad_writable_rc" "mbf::deploy::writable must reject '..' traversal paths"
    MBF_DEPLOY_WRITABLE_DIRS=()

    # 5. Lock owner token protection & optional MBF_DEPLOY_LOCK_TTL stale-lock recovery
    mbf::deploy::lock "deploy@web-01" "$deploy_path" "holder-a"
    assert_eq "yes" "$([ -r "${deploy_path}/.dep/deploy.lock/token" ] && echo yes || echo no)" "lock must record owner token"
    mbf::deploy::unlock --token "wrong-token" "deploy@web-01" "$deploy_path"
    assert_eq "yes" "$([ -d "${deploy_path}/.dep/deploy.lock" ] && echo yes || echo no)" "unlock with wrong --token must not remove another holder's lock"
    # Backdate lock timestamp to simulate a stale lock and reclaim with MBF_DEPLOY_LOCK_TTL=10
    printf '1000000000\n' > "${deploy_path}/.dep/deploy.lock/ts"
    MBF_DEPLOY_LOCK_TTL=10 mbf::deploy::lock "deploy@web-01" "$deploy_path" "holder-b"
    assert_contains "$(cat "${deploy_path}/.dep/deploy.lock/info")" "holder-b"
    mbf::deploy::unlock "deploy@web-01" "$deploy_path"
    assert_eq "no" "$([ -d "${deploy_path}/.dep/deploy.lock" ] && echo yes || echo no)" "explicit unlock must release lock"
}

function test_deploy_fetch_git_upload_release_and_dryrun() {
    local work_dir build_dir
    mbf::exec::tmpdir work_dir
    build_dir="${work_dir}/dist"
    mkdir -p "$build_dir"

    mock_cmd "ssh" 0
    mock_cmd "rsync" 0

    mbf::deploy::fetch_git "deploy@web-01" "/var/www/app/releases/r1" "git@github.com:acme/app.git" "v2.0.0"
    assert_called_with "ssh" "git clone --depth 1 --branch v2.0.0"

    mbf::deploy::upload_release "deploy@web-01" "$build_dir" "/var/www/app/releases/r1" --exclude="tests"
    assert_called_with "rsync" "deploy@web-01:/var/www/app/releases/r1/"

    # Interactive SSH login: bare host, with deploy_path (`-t` + `current`), status message, CLI dispatch, and missing-host error
    : > "$MBF_MOCK_LOG"
    local login_out
    login_out="$(mbf::deploy::login "deploy@web-01" 2>&1)"
    assert_contains "$login_out" "Opening interactive SSH shell"
    assert_not_contains "$login_out" "Executing: ssh"
    assert_called_with "ssh" "deploy@web-01"
    assert_not_called_with "ssh" "BatchMode=yes"

    : > "$MBF_MOCK_LOG"
    login_out="$(bash "${MBF_HOME}/bin/mbf" deploy login "deploy@web-01" "/var/www/app" 2>&1)"
    assert_contains "$login_out" "Opening interactive SSH shell in /var/www/app"
    assert_called_with "ssh" "-t"
    assert_called_with "ssh" "/var/www/app"
    assert_called_with "ssh" "exec"

    local login_rc=0
    CI=1 MBF_SSH_HOST="" mbf::deploy::login >/dev/null 2>&1 || login_rc=$?
    assert_eq "1" "$login_rc" "mbf::deploy::login must fail in CI when host is missing"

    # Interactive credential prompt fallback when initial SSH check fails
    local fake_home
    mbf::exec::tmpdir fake_home
    cat <<EOF > "${MBF_MOCK_BIN}/ssh"
#!/usr/bin/env bash
printf 'ssh %s\n' "\$*" >> "${MBF_MOCK_LOG}"
if [ -z "\${MBF_SSH_PASSWORD:-}" ] && [ -z "\${SSHPASS:-}" ]; then
    exit 255
fi
exit 0
EOF
    chmod +x "${MBF_MOCK_BIN}/ssh"
    cat <<EOF > "${MBF_MOCK_BIN}/sshpass"
#!/usr/bin/env bash
printf 'sshpass %s\n' "\$*" >> "${MBF_MOCK_LOG}"
[ "\$1" == "-e" ] && shift
"\$@"
EOF
    chmod +x "${MBF_MOCK_BIN}/sshpass"
    : > "$MBF_MOCK_LOG"
    login_out="$(HOME="$fake_home" CI="" MBF_SSH_FORCE_PROMPT=1 bash "${MBF_HOME}/bin/mbf" deploy login 10.0.0.8 /var/www/app 2>&1 <<'EOF'
ops
2222

DeploySecret99!
EOF
)"
    assert_contains "$login_out" "prompting for SSH details"
    assert_contains "$login_out" "Opening interactive SSH shell (port 2222) in /var/www/app"
    assert_called_with "sshpass" "-e ssh"
    assert_called_with "ssh" "-t -o ConnectTimeout=10"
    assert_called_with "ssh" "ops@10.0.0.8"
    mock_cmd "ssh" 0

    # Dry-run should not invoke ssh
    : > "$MBF_MOCK_LOG"
    MBF_DRYRUN="1"
    local dry_rel
    dry_rel="$(mbf::deploy::prepare "deploy@web-01" "/var/www/app" "20261119_999999" 2>/dev/null)"
    assert_eq "/var/www/app/releases/20261119_999999" "$dry_rel"
    mbf::deploy::login   "deploy@web-01" "/var/www/app" >/dev/null
    mbf::deploy::lock    "deploy@web-01" "/var/www/app" >/dev/null
    mbf::deploy::symlink "deploy@web-01" "/var/www/app" "$dry_rel" >/dev/null
    mbf::deploy::cleanup "deploy@web-01" "/var/www/app" 5 >/dev/null
    mbf::deploy::rollback "deploy@web-01" "/var/www/app" >/dev/null
    MBF_DRYRUN="0"
    assert_not_called_with "ssh"
}

run_test_suite "Plugin: Atomic Remote Deployment (plugins/deploy.sh)"
