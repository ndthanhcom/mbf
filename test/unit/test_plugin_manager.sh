#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test_helper.sh"
source "${MBF_HOME}/framework.sh"
mbf::use exec template
source "${MBF_HOME}/tools/plugin.sh"

function test_plugin_source_normalization_and_semver_compat() {
    assert_eq "https://github.com/ndthanhcom/mbf-linux-audit.git" \
        "$(_mbf_plugin_normalize_source "github.com/ndthanhcom/mbf-linux-audit")"
    assert_eq "https://github.com/ndthanhcom/mbf-linux-audit.git" \
        "$(_mbf_plugin_normalize_source "github.com/ndthanhcom/mbf-linux-audit/")"

    assert_eq "0" "$(_mbf_plugin_check_compat "1.0.0" ">=1.0.0 <=1.2.9" && echo 0 || echo 1)"
    assert_eq "0" "$(_mbf_plugin_check_compat "1.2.9" "v1.0.0 - v1.2.9" && echo 0 || echo 1)"
    assert_eq "1" "$(_mbf_plugin_check_compat "1.3.0" ">=1.0.0 <=1.2.9" && echo 0 || echo 1)"
    assert_eq "1" "$(_mbf_plugin_check_compat "0.9.9" ">=1.0.0 <=1.2.9" && echo 0 || echo 1)"
    assert_eq "0" "$(_mbf_plugin_check_compat "1.0.0" "1.0.0" && echo 0 || echo 1)"
}

function test_plugin_manifest_add_list_run_update_and_remove() {
    local work_dir data_dir repo_dir
    mbf::exec::tmpdir work_dir
    data_dir="${work_dir}/mbf_data"
    repo_dir="${work_dir}/sample-audit-repo"
    mkdir -p "${repo_dir}/plugins" "${repo_dir}/templates"

    export MBF_USER_DATA_DIR="$data_dir"
    export MBF_USER_PLUGINS_DIR="${data_dir}/plugins"

    cat <<'EOF' > "${repo_dir}/README.md"
# sample-audit

<!-- mbf:manifest:start -->
| Field | Value | Requirement |
| :--- | :--- | :--- |
| **name** | `sample-audit` | Mandatory |
| **version** | `1.0.0` | Mandatory |
| **mbf-compat** | `>=1.0.0 <=1.2.9` | Mandatory |
| **plugins** | `plugins/samplecheck.sh` | Mandatory |
| **requires** | `log`, `exec` | Mandatory |
| **mbf-api** | `1` | Optional |
| **scripts** | `run_audit.sh` | Optional |
| **templates** | `templates/` | Optional |
| **system-deps** | `awk` | Optional |
<!-- mbf:manifest:end -->
EOF

    cat <<'EOF' > "${repo_dir}/plugins/samplecheck.sh"
#!/usr/bin/env bash
# @mbf-module: samplecheck
# @mbf-api: 1
# mbf:requires log
function mbf::samplecheck::ping() {
    printf 'SAMPLECHECK_PONG\n'
}
EOF

    printf 'HELLO {{TARGET}}\n' > "${repo_dir}/templates/report.tpl"
    cat <<'EOF' > "${repo_dir}/run_audit.sh"
#!/usr/bin/env bash
printf 'AUDIT_SCRIPT_OK:%s\n' "${1:-none}"
EOF

    # 1. Install from local repo directory using README.md manifest
    mbf::plugin::add "$repo_dir" >/dev/null
    assert_file_exists "${data_dir}/.installed_plugins"
    assert_file_exists "${data_dir}/plugins/samplecheck.sh"
    assert_file_exists "${data_dir}/templates/report.tpl"
    assert_contains "$(cat "${data_dir}/.installed_plugins")" "sample-audit|1.0.0|"

    # 2. List & run extended script
    assert_contains "$(mbf::plugin::list)" "sample-audit"
    assert_eq "AUDIT_SCRIPT_OK:web01" "$(mbf::plugin::run "sample-audit" "run_audit.sh" "web01")"

    # 3. Verify template auto-discovery & plugin auto-discovery
    assert_contains "$(mbf::template::resolve "report.tpl")" "report.tpl"

    # 4. Update local repo package
    mbf::plugin::update "sample-audit" >/dev/null

    # 5. Clean removal deletes plugin, template, repo dir & registry entry
    mbf::plugin::remove "sample-audit" >/dev/null
    assert_eq "no" "$([ -f "${data_dir}/plugins/samplecheck.sh" ] && echo yes || echo no)"
    assert_eq "no" "$([ -f "${data_dir}/templates/report.tpl" ] && echo yes || echo no)"
    assert_eq "no" "$([ -d "${data_dir}/repos/sample-audit" ] && echo yes || echo no)"
    assert_not_contains "$(cat "${data_dir}/.installed_plugins")" "sample-audit|"

    # 6. Incompatible mbf-compat is rejected unless --force is passed
    local bad_repo="${work_dir}/future-repo"
    mkdir -p "${bad_repo}/plugins"
    cp "${repo_dir}/plugins/samplecheck.sh" "${bad_repo}/plugins/samplecheck.sh"
    cat <<'EOF' > "${bad_repo}/README.md"
<!-- mbf:manifest:start -->
| Field | Value |
| :--- | :--- |
| **name** | `future-pkg` |
| **version** | `2.0.0` |
| **mbf-compat** | `>=2.0.0 <=2.9.9` |
| **plugins** | `plugins/samplecheck.sh` |
| **requires** | `log` |
<!-- mbf:manifest:end -->
EOF
    local rc=0
    mbf::plugin::add "$bad_repo" >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc" "Incompatible mbf-compat must fail without --force"

    mbf::plugin::add "$bad_repo" --force >/dev/null 2>&1
    assert_file_exists "${data_dir}/plugins/samplecheck.sh"
    mbf::plugin::remove "future-pkg" >/dev/null

    unset MBF_USER_DATA_DIR MBF_USER_PLUGINS_DIR
}

function test_local_dir_cli_plugin_libs_and_standalone_export() {
    local work_dir data_dir local_pkg proj_dir bundle_dir
    mbf::exec::tmpdir work_dir
    data_dir="${work_dir}/user_data"
    local_pkg="${work_dir}/mbf-git-local"
    proj_dir="${work_dir}/my_project"
    bundle_dir="${work_dir}/exported_bundle"
    mkdir -p "${local_pkg}/lib" "${local_pkg}/plugins" "${local_pkg}/templates/git" "$proj_dir"

    export MBF_USER_DATA_DIR="$data_dir"
    export MBF_USER_PLUGINS_DIR="${data_dir}/plugins"

    cat <<'EOF' > "${local_pkg}/lib/semver.sh"
#!/usr/bin/env bash
# @mbf-module: semver
# @mbf-api: 1
# mbf:requires log
function mbf::semver::bump_patch() {
    local v="${1#v}"
    local maj min pat
    IFS='.' read -r maj min pat <<< "$v"
    printf 'v%s.%s.%s\n' "$maj" "$min" "$((pat + 1))"
}
EOF

    cat <<'EOF' > "${local_pkg}/plugins/git.sh"
#!/usr/bin/env bash
# @mbf-module: git
# @mbf-api: 1
# mbf:requires log exec semver template

# mbf:state_start
MBF_REQUIREMENTS="git"
# mbf:state_end

function mbf::git::next_tag() {
    local cur="${1:-v1.0.0}"
    mbf::semver::bump_patch "$cur"
}

function mbf::git::write_note() {
    local out_file="$1"
    local tag="$2"
    mbf::template::render "git/note.tpl" "$out_file" "TAG=${tag}"
}

function mbf::git::cli() {
    local sub="${1:-}"
    shift 1 2>/dev/null || true
    case "$sub" in
        ""|--helper)
            printf '  %-43s %s\n' \
                "mbf git next-tag [ver]" "Calculate next patch release tag" \
                "mbf git status" "Show short git status"
            ;;
        next-tag) mbf::git::next_tag "${1:-v1.0.0}" ;;
        status)   printf 'GIT_STATUS_CLEAN\n' ;;
        *)        mbf::log::error "Unknown command: mbf git ${sub}"; return 1 ;;
    esac
}
EOF

    cat <<'EOF' > "${local_pkg}/templates/git/note.tpl"
# @mbf-vars: TAG
RELEASE_NOTE={{TAG}}
EOF

    local add_out
    add_out="$(bash "${MBF_HOME}/bin/mbf" plugin add "$local_pkg" 2>&1)"
    assert_contains "$add_out" "Injected CLI commands for 'mbf git'"
    assert_contains "$add_out" "mbf git next-tag"
    assert_file_exists "${data_dir}/lib/semver.sh"
    assert_file_exists "${data_dir}/plugins/git.sh"
    assert_file_exists "${data_dir}/templates/git/note.tpl"

    assert_contains "$(bash "${MBF_HOME}/bin/mbf")" "mbf git next-tag"
    assert_contains "$(bash "${MBF_HOME}/bin/mbf" __complete 1 mbf "g")" "git"
    assert_contains "$(bash "${MBF_HOME}/bin/mbf" __complete 2 mbf git "")" "next-tag"
    assert_contains "$(bash "${MBF_HOME}/bin/mbf" __complete 3 mbf plugin remove "")" "mbf-git-local"

    assert_eq "v1.2.4" "$(bash "${MBF_HOME}/bin/mbf" git next-tag v1.2.3)"

    sed -i.bak 's/GIT_STATUS_CLEAN/GIT_STATUS_REFRESHED/' "${local_pkg}/plugins/git.sh" && rm -f "${local_pkg}/plugins/git.sh.bak"
    bash "${MBF_HOME}/bin/mbf" plugin update "mbf-git-local" >/dev/null 2>&1
    assert_eq "GIT_STATUS_REFRESHED" "$(bash "${MBF_HOME}/bin/mbf" git status)"

    cat <<'EOF' > "${proj_dir}/cut_release.sh"
#!/usr/bin/env bash
source "$(mbf --init)"
mbf::strict
mbf::use args git

function _rel_cmd_cut() {
    local base_ver="$1"
    local out_note="$2"
    local next_v
    next_v="$(mbf::git::next_tag "$base_ver")"
    mbf::git::write_note "$out_note" "$next_v"
    printf 'CUT=%s\n' "$next_v"
}

mbf::args::command "cut" "Cut a patch release"
mbf::args::dispatch "_rel_cmd" "$@"
EOF

    bash "${MBF_HOME}/bin/mbf" export "${proj_dir}/cut_release.sh" --bundle-dir "$bundle_dir"
    assert_file_exists "${bundle_dir}/cut_release.sh"
    assert_file_exists "${bundle_dir}/templates/git/note.tpl"
    assert_contains "$(cat "${bundle_dir}/INSTALL.md")" "git"

    local exp_body
    exp_body="$(cat "${bundle_dir}/cut_release.sh")"
    assert_contains "$exp_body" "function mbf::semver::bump_patch()"
    assert_contains "$exp_body" "function mbf::git::next_tag()"
    assert_contains "$exp_body" "function _rel_cmd_cut()"
    assert_not_contains "$exp_body" "function mbf::git::cli()"

    local note_out="${work_dir}/REL.txt"
    local standalone_out
    standalone_out="$(env -i PATH="$PATH" HOME="${HOME:-/tmp}" bash "${bundle_dir}/cut_release.sh" cut "v2.0.5" "$note_out")"
    assert_eq "CUT=v2.0.6" "$standalone_out"
    assert_eq "RELEASE_NOTE=v2.0.6" "$(cat "$note_out")"

    local bad_cli="${work_dir}/export.sh"
    cat <<'EOF' > "$bad_cli"
#!/usr/bin/env bash
# @mbf-module: export
# @mbf-api: 1
function mbf::export::cli() { printf '  mbf export foo   bad\n'; }
EOF
    local doc_rc=0
    bash "${MBF_HOME}/bin/mbf" doctor "$bad_cli" >/dev/null 2>&1 || doc_rc=$?
    assert_eq "1" "$doc_rc" "Doctor must reject CLI plugin colliding with core command"

    bash "${MBF_HOME}/bin/mbf" plugin remove "mbf-git-local" >/dev/null

    # 5. Security: reject path traversal in manifest name/paths and `plugin run`
    local evil_repo="${work_dir}/evil-pkg"
    mkdir -p "$evil_repo"
    cat <<'EOF' > "${evil_repo}/README.md"
<!-- mbf:manifest:start -->
| Field | Value |
| :--- | :--- |
| **name** | `../escape` |
| **version** | `1.0.0` |
| **mbf-compat** | `>=1.0.0` |
| **plugins** | `../../outside.sh` |
<!-- mbf:manifest:end -->
EOF
    local sec_rc=0
    mbf::plugin::add "$evil_repo" >/dev/null 2>&1 || sec_rc=$?
    assert_eq "1" "$sec_rc" "Manifest with path traversal must be rejected"
    sec_rc=0
    mbf::plugin::run "pkg" "../outside.sh" >/dev/null 2>&1 || sec_rc=$?
    assert_eq "1" "$sec_rc" "plugin run with '..' script path must be rejected"

    # 6. Transactional install: failing doctor check must NOT leave templates copied behind
    local broken_repo="${work_dir}/broken-tx-pkg"
    mkdir -p "${broken_repo}/plugins" "${broken_repo}/templates"
    printf 'SHOULD_NOT_INSTALL\n' > "${broken_repo}/templates/orphan.tpl"
    cat <<'EOF' > "${broken_repo}/plugins/badtx.sh"
#!/usr/bin/env bash
# @mbf-module: badtx
# @mbf-api: 1
function wrong_naming() { echo bad; }
EOF
    local tx_rc=0
    mbf::plugin::add "$broken_repo" >/dev/null 2>&1 || tx_rc=$?
    assert_eq "1" "$tx_rc" "Broken plugin package must fail install"
    assert_eq "no" "$([ -f "${data_dir}/templates/orphan.tpl" ] && echo yes || echo no)" "Failed install must not leave templates behind"

    unset MBF_USER_DATA_DIR MBF_USER_PLUGINS_DIR
}

run_test_suite "Manifest-Driven Plugin Manager (tools/plugin.sh)"
