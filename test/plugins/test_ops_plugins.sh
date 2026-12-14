#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test_helper.sh"
source "${MBF_HOME}/framework.sh"
mbf::use cron backup notify exec

function test_cron_plugin_prefix_collision_and_strict_guarded_run() {
    local work_dir
    mbf::exec::tmpdir work_dir
    export MBF_CRONTAB_FILE="${work_dir}/crontab"
    export MBF_LOCK_DIR="$work_dir"

    printf '0 0 * * * /usr/bin/existing_unmanaged_job\n' > "$MBF_CRONTAB_FILE"

    # Regression B1: removing `backup` must NOT remove `backup_db`
    mbf::cron::set "backup_db" "0 1 * * *" "/usr/local/bin/backup-db.sh"
    mbf::cron::set "backup"    "0 2 * * *" "/usr/local/bin/backup-files.sh"
    mbf::cron::remove "backup"
    assert_eq "1" "$(mbf::cron::list | grep -c "mbf:id=backup_db")"
    assert_eq "0" "$(mbf::cron::list | grep -c "mbf:id=backup$" || true)"

    mbf::cron::disable "backup_db"
    assert_contains "$(cat "$MBF_CRONTAB_FILE")" "#MBF_DISABLED# 0 1 * * *"

    mbf::cron::enable "backup_db"
    assert_not_contains "$(cat "$MBF_CRONTAB_FILE")" "#MBF_DISABLED#"

    # Regression B9: removing the last managed cron job when file has no other lines must succeed under strict mode
    : > "$MBF_CRONTAB_FILE"
    mbf::cron::set "only_job" "*/5 * * * *" "/usr/bin/true"
    mbf::cron::remove "only_job"
    assert_eq "0" "$(mbf::cron::list | grep -c "mbf:id=only_job" || true)"

    # Newline injection guard in mbf::cron::set
    local nl_rc=0
    mbf::cron::set "bad_job" "0 1 * * *" $'/bin/true\n* * * * * /bin/evil' >/dev/null 2>&1 || nl_rc=$?
    assert_eq "1" "$nl_rc" "mbf::cron::set must reject newlines in command"
    nl_rc=0
    mbf::cron::set $'bad\nid' "0 1 * * *" "/bin/true" >/dev/null 2>&1 || nl_rc=$?
    assert_eq "1" "$nl_rc" "mbf::cron::set must reject newlines in job_id"

    # Regression B8: under mbf::strict, a failing run_guarded command must still release lock & trigger alert
    local alert_file="${work_dir}/alert_fired.txt"
    function mbf::notify::alert() {
        printf '%s|%s\n' "$1" "$2" > "$alert_file"
    }
    local guard_rc=0
    mbf::cron::run_guarded "failing_indexer" false >/dev/null 2>&1 || guard_rc=$?
    assert_eq "1" "$guard_rc"
    assert_eq "no" "$([ -d "${work_dir}/mbf.cron_failing_indexer.lock" ] && echo yes || echo no)"
    assert_file_exists "$alert_file"
    assert_contains "$(cat "$alert_file")" "Cron Failed: failing_indexer"
}

function test_backup_plugin_archive_verify_and_prune() {
    local work_dir src_dir dest_dir archive
    mbf::exec::tmpdir work_dir
    src_dir="${work_dir}/magento_media"
    dest_dir="${work_dir}/backups"
    mkdir -p "$src_dir"
    printf 'catalog_product_image\n' > "${src_dir}/hero.jpg"

    local dry_arch_err
    dry_arch_err="$(NO_COLOR=1 MBF_DRYRUN=1 mbf::backup::archive_dir "$src_dir" "${work_dir}/dry_backups" "m2_dry" 2>&1)"
    assert_contains "$dry_arch_err" "[DRYRUN] Would execute: tar -czf"
    assert_eq "no" "$([ -d "${work_dir}/dry_backups" ] && echo yes || echo no)" "Dry-run archive_dir must not create dest_dir"

    archive="$(MBF_LOG_STDERR=0 mbf::backup::archive_dir "$src_dir" "$dest_dir" "m2_media")"
    assert_not_contains "$archive" "Executing:"
    assert_file_exists "$archive"
    assert_file_exists "${archive}.sha256"
    mbf::backup::verify "$archive"
    mbf::backup::prune "$dest_dir" 7
    assert_file_exists "$archive" "Recent backup should not be pruned"

    # Retention floor: even if all archives are older than keep_days, at least min_keep (default 1) survives
    local old_dir="${work_dir}/old_backups"
    mkdir -p "$old_dir"
    printf 'old1\n' > "${old_dir}/app_old1.tar.gz"
    printf 'sha1\n' > "${old_dir}/app_old1.tar.gz.sha256"
    printf 'old2\n' > "${old_dir}/app_old2.tar.gz"
    printf 'sha2\n' > "${old_dir}/app_old2.tar.gz.sha256"
    touch -t 202001010000 "${old_dir}/app_old1.tar.gz" "${old_dir}/app_old1.tar.gz.sha256"
    touch -t 202001020000 "${old_dir}/app_old2.tar.gz" "${old_dir}/app_old2.tar.gz.sha256"

    local dry_prune
    dry_prune="$(NO_COLOR=1 MBF_DRYRUN=1 mbf::backup::prune "$old_dir" 7 2>&1)"
    assert_contains "$dry_prune" "[DRYRUN] Would execute: rm -f ${old_dir}/app_old1.tar.gz"
    assert_file_exists "${old_dir}/app_old1.tar.gz" "Dry-run prune must not delete files"

    mbf::backup::prune "$old_dir" 7
    assert_eq "no" "$([ -f "${old_dir}/app_old1.tar.gz" ] && echo yes || echo no)" "Older excess backup must be pruned"
    assert_eq "no" "$([ -f "${old_dir}/app_old1.tar.gz.sha256" ] && echo yes || echo no)" "Older excess checksum must be pruned"
    assert_file_exists "${old_dir}/app_old2.tar.gz" "Newest backup must be preserved by default min_keep=1"
    assert_file_exists "${old_dir}/app_old2.tar.gz.sha256" "Newest backup checksum must be preserved by default min_keep=1"

    # Passing min_keep=0 disables the retention floor
    mbf::backup::prune "$old_dir" 7 0
    assert_eq "no" "$([ -f "${old_dir}/app_old2.tar.gz" ] && echo yes || echo no)" "min_keep=0 must allow pruning last old backup"
}

run_test_suite "Plugins: Cron & Backup"
