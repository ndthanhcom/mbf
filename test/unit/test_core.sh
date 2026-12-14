#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test_helper.sh"
source "${MBF_HOME}/framework.sh"

function test_module_loading_predicates_and_custom_plugin_resolution() {
    mbf::use exec system config

    assert_eq "0" "$(mbf::is_loaded exec && echo 0 || echo 1)"
    assert_eq "0" "$(mbf::is_loaded system && echo 0 || echo 1)"
    assert_eq "0" "$(declare -F mbf::config::set >/dev/null && echo 0 || echo 1)"

    mock_cmd "sudo" 0
    MBF_SUDO="1" mbf::init
    mbf::exec::init_sudo
    MBF_SUDO="0"

    local proj_dir plugin_log_file
    mbf::exec::tmpdir proj_dir
    mbf::exec::tmpfile plugin_log_file
    mkdir -p "${proj_dir}/plugins"
    cat <<'EOF' > "${proj_dir}/plugins/magento.sh"
#!/usr/bin/env bash
# @mbf-module: magento
# mbf:requires log exec
function mbf::magento::cache_flush() {
    echo "FLUSHED_M2_CACHE"
}
EOF

    MBF_PLUGIN_PATH="${proj_dir}/plugins"
    MBF_LOG="1"
    MBF_DEBUG_PLUGIN="1"
    MBF_LOG_FILE="$plugin_log_file"
    assert_eq "0" "$(mbf::log::is_debug_plugin && echo 0 || echo 1)"
    mbf::use magento 2>/dev/null
    MBF_DEBUG_PLUGIN="0"
    MBF_LOG="0"

    assert_contains "$(cat "$plugin_log_file")" "[PLUGIN-DEBUG]"
    assert_contains "$(cat "$plugin_log_file")" "Loading library/plugin 'magento'"
    assert_eq "FLUSHED_M2_CACHE" "$(mbf::magento::cache_flush)"
}

function test_exec_dryrun_sudo_as_user_locks_and_steps() {
    mbf::use exec
    local work_dir
    mbf::exec::tmpdir work_dir
    local marker_file="${work_dir}/deployed.txt"

    MBF_DRYRUN="1"
    assert_eq "0" "$(mbf::is_dryrun && echo 0 || echo 1)"
    mbf::exec::run touch "$marker_file" >/dev/null
    assert_eq "no" "$([ -f "$marker_file" ] && echo yes || echo no)"

    MBF_DRYRUN="0"
    local rc=0
    mbf::exec::run false >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc" "mbf::exec::run should return non-zero without exiting caller shell"

    mock_cmd "sudo" 0 "SUDO_RAN_OK"
    mock_cmd "systemctl" 0
    mbf::exec::sudo systemctl reload nginx >/dev/null
    mbf::exec::as_user "www-data" php bin/magento cache:clean >/dev/null
    assert_called_with "sudo" "-H -u www-data -- php bin/magento cache:clean"

    # Concurrency lock + Stale lock recovery from crashed process
    MBF_LOCK_DIR="$work_dir"
    MBF_STATE_FILE="${work_dir}/deploy.steps"

    mkdir -p "${work_dir}/mbf.m2_deploy.lock"
    printf '999999\n' > "${work_dir}/mbf.m2_deploy.lock/pid"
    mbf::exec::lock_acquire "m2_deploy" 0 2>/dev/null
    assert_eq "0" "$?" "mbf::exec::lock_acquire should recover stale lock from dead PID"

    rc=0
    mbf::exec::lock_acquire "m2_deploy" 0 >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc" "Concurrent lock acquisition with live PID should fail"
    mbf::exec::lock_release "m2_deploy"

    # Regression: EXIT cleanup from a process that released its lock must not delete another PID's lock
    (
        MBF_LOCK_DIR="$work_dir"
        mbf::exec::lock_acquire "handoff_lock" 0
        mbf::exec::lock_release "handoff_lock"
        mkdir -p "${work_dir}/mbf.handoff_lock.lock"
        printf '987654\n' > "${work_dir}/mbf.handoff_lock.lock/pid"
    )
    assert_eq "987654" "$(cat "${work_dir}/mbf.handoff_lock.lock/pid")"
    rm -rf "${work_dir}/mbf.handoff_lock.lock"

    # Idempotent deployment step checkpointing
    local count_file="${work_dir}/migration_runs"
    printf '0\n' > "$count_file"
    function _run_db_migration() {
        local c
        c="$(cat "$count_file")"
        printf '%d\n' $((c + 1)) > "$count_file"
    }

    assert_eq "1" "$(mbf::exec::step_done "01_setup_upgrade" && echo 0 || echo 1)"

    # Regression: step_run under MBF_DRYRUN=1 must NOT mark the step completed
    MBF_DRYRUN="1"
    local dry_exec_out dry_json_out dry_color_out dry_legacy_out
    dry_exec_out="$(NO_COLOR=1 mbf::exec::run echo hello_dryrun 2>&1)"
    assert_contains "$dry_exec_out" "[DRYRUN] Would execute: echo hello_dryrun"
    assert_not_contains "$dry_exec_out" "[INFO] Executing:"

    dry_json_out="$(MBF_LOG_FORMAT=json mbf::is_dryrun "Would reload nginx" 2>&1)"
    assert_contains "$dry_json_out" '"level":"DRYRUN"'
    assert_contains "$dry_json_out" '"message":"Would reload nginx"'

    dry_color_out="$(FORCE_COLOR=1 NO_COLOR="" mbf::is_dryrun "Color preview" 2>&1)"
    assert_contains "$dry_color_out" $'\033[1;33m[DRYRUN]'

    dry_legacy_out="$(NO_COLOR=1 mbf::log::info "[DRYRUN] Legacy plugin preview" 2>&1)"
    assert_contains "$dry_legacy_out" "[DRYRUN] Legacy plugin preview"
    assert_not_contains "$dry_legacy_out" "[INFO]"

    # MBF_EXEC_QUIET=1 still emits [DRYRUN] preview, while suppressing Executing/Command failed in real runs
    local quiet_dry quiet_real quiet_err quiet_rc=0
    quiet_dry="$(NO_COLOR=1 MBF_EXEC_QUIET=1 mbf::exec::run echo quiet_dry 2>&1)"
    assert_contains "$quiet_dry" "[DRYRUN] Would execute: echo quiet_dry"

    mbf::exec::step_run "01_setup_upgrade" mbf::exec::run true >/dev/null 2>&1
    MBF_DRYRUN="0"
    assert_eq "1" "$(mbf::exec::step_done "01_setup_upgrade" && echo 0 || echo 1)" "Dry-run must not persist step completion"

    quiet_real="$(NO_COLOR=1 MBF_EXEC_QUIET=1 mbf::exec::run echo quiet_ok 2>&1)"
    assert_eq "quiet_ok" "$quiet_real"
    quiet_err="$(NO_COLOR=1 MBF_EXEC_QUIET=1 mbf::exec::run false 2>&1)" || quiet_rc=$?
    assert_eq "1" "$quiet_rc"
    assert_eq "" "$quiet_err"

    mbf::exec::step_run "01_setup_upgrade" _run_db_migration >/dev/null
    assert_eq "0" "$(mbf::exec::step_done "01_setup_upgrade" && echo 0 || echo 1)"
    mbf::exec::step_mark "02_manual_checkpoint"
    assert_eq "0" "$(mbf::exec::step_done "02_manual_checkpoint" && echo 0 || echo 1)"
    mbf::exec::step_run "01_setup_upgrade" _run_db_migration >/dev/null
    assert_eq "1" "$(cat "$count_file")" "Idempotent step should only run once"

    # Verify tmpfile/tmpdir handle spaces and single quotes in TMPDIR safely
    local weird_tmp="${work_dir}/dir with 'quotes'"
    mkdir -p "$weird_tmp"
    local q_file=""
    (
        TMPDIR="$weird_tmp" mbf::exec::tmpfile q_file
        assert_file_exists "$q_file"
    )
    assert_eq "0" "$(find "$weird_tmp" -type f | wc -l | tr -d ' ')" "Quoted tmpfile should be cleaned up on subshell exit"

    # Verify subshell lock_acquire writes BASHPID (not parent $$)
    local lock_pid=""
    lock_pid="$(
        mbf::exec::lock_acquire "subshell_pid_test" 0
        cat "${work_dir}/mbf.subshell_pid_test.lock/pid"
    )"
    assert_ne "$$" "$lock_pid" "Subshell lock should record BASHPID rather than parent PID"
}

function test_exec_retry_lifo_on_exit_traps_and_strict_mode() {
    mbf::use exec
    local work_dir attempt_file lifo_file
    mbf::exec::tmpdir work_dir
    attempt_file="${work_dir}/attempts"
    lifo_file="${work_dir}/lifo.log"
    printf '0\n' > "$attempt_file"

    function _flaky_healthcheck() {
        local n
        n="$(cat "$attempt_file")"
        n=$((n + 1))
        printf '%d\n' "$n" > "$attempt_file"
        [ "$n" -ge 3 ]
    }

    mbf::exec::retry 3 0 _flaky_healthcheck >/dev/null 2>&1
    assert_eq "3" "$(cat "$attempt_file")"

    # Verify LIFO execution order of multiple on_exit hooks in a subshell
    (
        mbf::exec::on_exit "printf 'first_registered\n' >> '$lifo_file'"
        mbf::exec::on_exit "printf 'second_registered\n' >> '$lifo_file'"
    )
    assert_eq $'second_registered\nfirst_registered' "$(cat "$lifo_file")"

    # Verify mbf::strict error trap logs failing command and line number
    local strict_out rc=0
    strict_out="$(bash -c "source '${MBF_HOME}/framework.sh'; mbf::strict; false" 2>&1)" || rc=$?
    assert_eq "1" "$rc"
    assert_contains "$strict_out" "exited with status 1"

    # Verify Bash version guard rejects Bash < 4.3 (e.g. macOS Bash 3.2 and Bash 4.2)
    local bash3_out b3_rc=0
    bash3_out="$(MBF_BASH_MAJOR_OVERRIDE=3 MBF_BASH_MINOR_OVERRIDE=2 bash -c "source '${MBF_HOME}/framework.sh'" 2>&1)" || b3_rc=$?
    assert_eq "1" "$b3_rc"
    assert_contains "$bash3_out" "Bash >= 4.3 is required"

    local bash42_out b42_rc=0
    bash42_out="$(MBF_BASH_MAJOR_OVERRIDE=4 MBF_BASH_MINOR_OVERRIDE=2 bash -c "source '${MBF_HOME}/framework.sh'" 2>&1)" || b42_rc=$?
    assert_eq "1" "$b42_rc"
    assert_contains "$bash42_out" "Bash >= 4.3 is required"
}

function test_logger_literal_backslashes_stderr_mode_and_die() {
    mbf::use exec
    local custom_log
    mbf::exec::tmpfile custom_log
    rm -f "$custom_log"

    MBF_LOG="0"
    MBF_DEBUG="0"
    MBF_LOG_FILE="$custom_log"
    mbf::log::info "Starting Nginx reload" >/dev/null
    assert_eq "1" "$(mbf::log::is_file_enabled && echo 0 || echo 1)"
    assert_eq "no" "$([ -f "$custom_log" ] && echo yes || echo no)"

    # Regression B5: literal backslashes (`C:\new\table`) must not be expanded as `\n` / `\t`
    local bs_out
    bs_out="$(NO_COLOR=1 mbf::log::info 'Windows path C:\new\table' 2>&1)"
    assert_contains "$bs_out" 'C:\new\table'

    # Default MBF_LOG_STDERR=1 sends info/ok to stderr so `$(...)` stays clean; MBF_LOG_STDERR=0 opts into stdout
    local stdout_captured stdout_optin
    stdout_captured="$(mbf::log::info "Progress message" 2>/dev/null; mbf::log::ok "Done" 2>/dev/null; printf 'PURE_DATA')"
    assert_eq "PURE_DATA" "$stdout_captured"
    stdout_optin="$(MBF_LOG_STDERR=0 NO_COLOR=1 mbf::log::info "Legacy stdout")"
    assert_contains "$stdout_optin" "Legacy stdout"

    MBF_LOG="1"
    mbf::log::info "Deploying release 20261116" >/dev/null
    mbf::log::warn "High memory usage" 2>/dev/null
    mbf::log::error "Upstream PHP-FPM socket timeout" 2>/dev/null
    assert_file_exists "$custom_log"
    local log_content
    log_content="$(cat "$custom_log")"
    assert_contains "$log_content" "Deploying release 20261116"
    assert_contains "$log_content" "Upstream PHP-FPM socket timeout"

    rm -f "$custom_log"
    MBF_LOG="0"
    MBF_DEBUG="1"
    assert_eq "0" "$(mbf::log::is_debug && echo 0 || echo 1)"
    local dbg_out
    dbg_out="$(mbf::log::debug "Varnish purge status=200" 2>&1)"
    assert_contains "$dbg_out" "[DEBUG]"
    assert_contains "$dbg_out" "test_logger_literal_backslashes_stderr_mode_and_die"
    mbf::log::debug_plugin "Custom plugin trace" 2>/dev/null
    assert_eq "no" "$([ -f "$custom_log" ] && echo yes || echo no)" "debug/debug_plugin must not write MBF_LOG_FILE when MBF_LOG=0"
    mbf::log::write_file "AUDIT" "Manual audit entry"
    assert_contains "$(mbf::log::stack_trace)" "Stack trace:"

    ( mbf::log::xtrace_on; mbf::log::xtrace_off ) >/dev/null 2>&1

    local die_out die_rc=0
    die_out="$( (mbf::die "Fatal configuration error") 2>&1 )" || die_rc=$?
    assert_eq "1" "$die_rc"
    assert_contains "$die_out" "Fatal configuration error"

    # Phase 3: Secret redaction, JSON log format, and CI annotations
    mbf::log::redact "ghp_SUPERSECRET123"
    local redact_out json_out ci_out
    redact_out="$(NO_COLOR=1 mbf::log::info "Using token=ghp_SUPERSECRET123" 2>&1)"
    assert_contains "$redact_out" "Using token=***"
    assert_not_contains "$redact_out" "ghp_SUPERSECRET123"

    json_out="$(MBF_LOG_FORMAT=json mbf::log::info 'Hello "world" ghp_SUPERSECRET123' 2>&1)"
    assert_contains "$json_out" '"level":"INFO"'
    assert_contains "$json_out" 'Hello \"world\" ***'
    assert_not_contains "$json_out" "ghp_SUPERSECRET123"

    ci_out="$(MBF_LOG_CI=1 mbf::log::warn "Disk 90% full" 2>/dev/null)"
    assert_eq "::warning::Disk 90% full" "$ci_out"
    local ci_err
    ci_err="$(MBF_LOG_CI=1 mbf::log::error "Deploy failed" 2>/dev/null)"
    assert_eq "::error::Deploy failed" "$ci_err"

    # Phase 4: MBF_LOG_LEVEL threshold filtering & _mbf_replace_file temp-leak guard
    local lvl_info lvl_warn
    lvl_info="$(MBF_LOG_LEVEL=warn mbf::log::info "SHOULD_BE_FILTERED" 2>&1)"
    assert_eq "" "$lvl_info" "MBF_LOG_LEVEL=warn must suppress INFO logs"
    lvl_warn="$(MBF_LOG_LEVEL=warn mbf::log::warn "KEEP_THIS_WARN" 2>&1)"
    assert_contains "$lvl_warn" "KEEP_THIS_WARN"

    local rep_dir
    mbf::exec::tmpdir rep_dir
    printf 'hello_new\n' | _mbf_replace_file "${rep_dir}/nested/new.conf"
    assert_eq "hello_new" "$(cat "${rep_dir}/nested/new.conf")"
    local leaked_tmps
    leaked_tmps="$(find "$rep_dir" -name '*.mbf.tmp.*')"
    assert_eq "" "$leaked_tmps" "_mbf_replace_file must not leak temp files on new file creation"

    # Read-only (0444) existing file must still replace atomically without permission error
    local ro_file="${rep_dir}/readonly.conf"
    printf 'old_ro\n' > "$ro_file"
    chmod 0444 "$ro_file"
    printf 'new_ro\n' | _mbf_replace_file "$ro_file"
    assert_eq "new_ro" "$(cat "$ro_file")"
    chmod 0644 "$ro_file" 2>/dev/null || true
    leaked_tmps="$(find "$rep_dir" -name '*.mbf.tmp.*')"
    assert_eq "" "$leaked_tmps" "_mbf_replace_file must not leak temp files on read-only replace"

    # Per-user runtime dir default (no shared world-writable /tmp/mbf.log)
    assert_ne "" "${MBF_RUNTIME_DIR:-}"
    assert_ne "/tmp/mbf.log" "$(unset MBF_LOG_FILE; source "${MBF_HOME}/lib/log.sh"; printf '%s' "$MBF_LOG_FILE")"
}

function test_exec_timeout_confirm_and_exp_backoff() {
    mbf::use exec

    # mbf::exec::timeout success and dry-run
    assert_eq "FAST_OK" "$(mbf::exec::timeout 5 echo "FAST_OK")"
    MBF_DRYRUN="1"
    local dry_to
    dry_to="$(mbf::exec::timeout 2 sleep 10 2>&1)"
    assert_contains "$dry_to" "[DRYRUN]"
    MBF_DRYRUN="0"

    # mbf::exec::confirm respects MBF_YES and CI defaults
    assert_eq "0" "$(MBF_YES=1 mbf::exec::confirm "Proceed?" "n" && echo 0 || echo 1)"
    assert_eq "1" "$(MBF_YES=0 CI=1 mbf::exec::confirm "Proceed?" "n" && echo 0 || echo 1)"
    assert_eq "0" "$(MBF_YES=0 CI=1 mbf::exec::confirm "Proceed?" "y" && echo 0 || echo 1)"

    # mbf::exec::prompt & prompt_secret in CI / non-interactive mode (with auto-redaction)
    local p_val="" p_rc=0
    CI=1 mbf::exec::prompt p_val "Enter domain" "app.example.com"
    assert_eq "app.example.com" "$p_val"
    CI=1 mbf::exec::prompt p_val "Required input" 2>/dev/null || p_rc=$?
    assert_eq "1" "$p_rc"

    local p_sec="SuperSecretTok_42"
    CI=1 mbf::exec::prompt_secret p_sec "Enter API token"
    assert_eq "SuperSecretTok_42" "$p_sec"
    assert_not_contains "$(NO_COLOR=1 mbf::log::info "Using ${p_sec}" 2>&1)" "SuperSecretTok_42"
    local p_unset="" sec_rc=0
    CI=1 mbf::exec::prompt_secret p_unset "Enter missing token" 2>/dev/null || sec_rc=$?
    assert_eq "1" "$sec_rc"

    # Exponential backoff retry with delay=0 completes cleanly
    MBF_RETRY_BACKOFF=exp mbf::exec::retry 2 0 true >/dev/null
}

function test_scripts_in_dir_and_mbf_update() {
    mbf::use exec
    local hooks_dir
    mbf::exec::tmpdir hooks_dir

    printf '#!/usr/bin/env bash\necho "hook_01_backup_db"\n' > "${hooks_dir}/01_backup.sh"
    printf '#!/usr/bin/env bash\necho "hook_02_warm_cache"\n' > "${hooks_dir}/02_warm.sh"
    chmod +x "${hooks_dir}/01_backup.sh" "${hooks_dir}/02_warm.sh"

    local dir_out
    dir_out="$(mbf::exec::scripts_in_dir "$hooks_dir" bash sh)"
    assert_contains "$dir_out" "hook_01_backup_db"
    assert_contains "$dir_out" "hook_02_warm_cache"

    local mock_mbf="${hooks_dir}/mock_mbf"
    mkdir -p "${mock_mbf}/.git"
    mock_cmd "git" 0
    MBF_DRYRUN="1"
    local upd_out sw_out
    upd_out="$(MBF_HOME="$mock_mbf" mbf::update "master" 2>&1)"
    assert_contains "$upd_out" "git -C"
    sw_out="$(MBF_HOME="$mock_mbf" mbf::switch_version "v1.0.0" 2>&1)"
    assert_contains "$sw_out" "checkout 'v1.0.0'"
    MBF_DRYRUN="0"

    local list_v
    list_v="$(MBF_HOME="$mock_mbf" mbf::list_versions)"
    assert_contains "$list_v" "Current: v1.0.0"

    # Verify built-in version management & monthly periodic update check
    assert_eq "1.0.0" "$(mbf::version)"
    assert_eq "2592000" "$MBF_UPDATE_CHECK_INTERVAL"
    assert_eq "${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/mbf/version_check" "$MBF_UPDATE_CHECK_FILE"
    assert_eq "0" "$(_mbf_version_gt "2.0.0" "1.9.9" && echo 0 || echo 1)"
    assert_eq "0" "$(_mbf_version_gt "1.1.0" "1.0.9" && echo 0 || echo 1)"
    assert_eq "0" "$(_mbf_version_gt "1.0.1" "1.0.0" && echo 0 || echo 1)"
    assert_eq "1" "$(_mbf_version_gt "1.0.0" "1.0.0" && echo 0 || echo 1)"

    local cache_file="${hooks_dir}/.version_check"
    export MBF_UPDATE_CHECK_FILE="$cache_file"

    # 1. Stale/missing cache: fetches remote version via curl and prompts user to run `mbf update`
    mock_cmd "curl" 0 'MBF_VERSION="1.2.0"'
    local chk_out
    chk_out="$(mbf::check_update --force 2>&1)"
    assert_contains "$chk_out" "A new version of mbf is available: v1.2.0 (current: v1.0.0). Run 'mbf version update' to upgrade."
    assert_file_exists "$cache_file"
    assert_contains "$(cat "$cache_file")" " 1.2.0"

    # 2. Fresh cache within 30-day interval: reads cached version without calling curl
    : > "$MBF_MOCK_LOG"
    printf '%s 1.0.0\n' "$(date +%s)" > "$cache_file"
    chk_out="$(mbf::check_update 2>&1)"
    assert_eq "" "$(cat "$MBF_MOCK_LOG")" "Fresh monthly cache must not invoke curl"
    unset MBF_UPDATE_CHECK_FILE
}

run_test_suite "Core Loader, Extensions, Strict Mode, Log & Exec"
