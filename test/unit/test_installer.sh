#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test_helper.sh"
source "${MBF_HOME}/framework.sh"
mbf::use exec

function test_installer_rc_file_and_idempotency() {
    local mock_dir
    mbf::exec::tmpdir mock_dir
    local mock_rc="${mock_dir}/.bashrc"
    # Pre-populate with CRLF old MBF block + legacy unmarked line to verify full replacement
    printf '# Existing user bashrc\nexport EDITOR=vim\nexport MBF_HOME="/old/legacy/mbf"\n# >>> mbf initialize >>>\r\nexport MBF_HOME="/stale/mbf"\r\nexport PATH="$MBF_HOME/bin:$PATH"\r\n# <<< mbf initialize <<<\r\n' > "$mock_rc"

    bash "${MBF_HOME}/install.sh" --in-place --rc-file "$mock_rc" >/dev/null
    local first_rc
    first_rc="$(cat "$mock_rc")"
    bash "${MBF_HOME}/install.sh" --in-place --rc-file "$mock_rc" >/dev/null

    assert_eq "$first_rc" "$(cat "$mock_rc")" "Re-running install.sh must produce byte-identical rc file"
    assert_contains "$first_rc" "export EDITOR=vim"
    assert_contains "$first_rc" "export MBF_HOME="
    assert_contains "$first_rc" "export PATH=\"\$MBF_HOME/bin:\$PATH\""
    assert_contains "$first_rc" 'eval "$(mbf completion bash)"'
    assert_not_contains "$first_rc" "/old/legacy/mbf"
    assert_not_contains "$first_rc" "/stale/mbf"
    assert_eq "1" "$(grep -c "# >>> mbf initialize >>>" "$mock_rc")"

    # Verify zsh rc file gets zsh completion
    local mock_zshrc="${mock_dir}/.zshrc"
    printf '# User zshrc\n' > "$mock_zshrc"
    bash "${MBF_HOME}/install.sh" --in-place --rc-file "$mock_zshrc" >/dev/null
    assert_contains "$(cat "$mock_zshrc")" 'eval "$(mbf completion zsh)"'

    # Requirements check: fail fast on Bash < 4.3
    local req_rc=0 req_out=""
    req_out="$(MBF_BASH_MAJOR_OVERRIDE=4 MBF_BASH_MINOR_OVERRIDE=2 bash "${MBF_HOME}/install.sh" --in-place --rc-file "$mock_rc" 2>&1)" || req_rc=$?
    assert_eq "1" "$req_rc" "install.sh must fail on Bash < 4.3"
    assert_contains "$req_out" "Bash >= 4.3 is required"

    # Requirements check: fail fast when git is missing
    local no_git_bin="${mock_dir}/no_git_bin" tool tool_path
    mkdir -p "$no_git_bin"
    for tool in awk sed grep mktemp; do
        tool_path="$(command -v "$tool")"
        printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$tool_path" > "${no_git_bin}/${tool}"
        chmod +x "${no_git_bin}/${tool}"
    done
    req_rc=0
    req_out="$(PATH="$no_git_bin" "$BASH" "${MBF_HOME}/install.sh" --in-place --rc-file "$mock_rc" 2>&1)" || req_rc=$?
    assert_eq "1" "$req_rc" "install.sh must fail when git is missing"
    assert_contains "$req_out" "missing required tool(s): git"
}

function test_mbf_cli_list_ranks_new_ext_doctor_and_unknown_cmd() {
    local mock_dir
    mbf::exec::tmpdir mock_dir

    local init_path ver_out
    init_path="$(bash "${MBF_HOME}/bin/mbf" --init)"
    assert_eq "${MBF_HOME}/framework.sh" "$init_path"
    assert_eq "${MBF_HOME}/framework.sh" "$(bash "${MBF_HOME}/bin/mbf" init)"
    ver_out="$(bash "${MBF_HOME}/bin/mbf" version)"
    assert_eq "mbf v1.0.0" "$ver_out"

    local list_out
    list_out="$(bash "${MBF_HOME}/bin/mbf" list)"
    assert_contains "$list_out" "Core Libraries"
    assert_contains "$list_out" "Plugins"
    assert_contains "$list_out" "mbf::ai::ask"
    assert_contains "$list_out" "mbf::backup::archive_dir"
    assert_contains "$list_out" "mbf::config::set"

    # Generate new script and new custom plugin via `mbf new`
    local new_script="${mock_dir}/deploy.sh"
    local new_plugin="${mock_dir}/jenkins.sh"
    bash "${MBF_HOME}/bin/mbf" new "$new_script" >/dev/null
    bash "${MBF_HOME}/bin/mbf" new --plugin "$new_plugin" >/dev/null

    assert_file_exists "$new_script"
    assert_file_exists "$new_plugin"
    assert_contains "$(cat "$new_plugin")" "# @mbf-module: jenkins"
    assert_contains "$(cat "$new_plugin")" "function mbf::jenkins::run()"

    # Validate generated plugin with `mbf doctor`
    bash "${MBF_HOME}/bin/mbf" doctor "$new_plugin" >/dev/null

    # Unknown CLI command must exit with status 1
    local unk_rc=0
    bash "${MBF_HOME}/bin/mbf" unknown_subcommand >/dev/null 2>&1 || unk_rc=$?
    assert_eq "1" "$unk_rc"
}

function test_public_api_contract_matches_documentation() {
    # Every public `mbf::*` function in framework.sh, lib/*.sh, and plugins/*.sh
    # must be documented in docs/libraries.md or docs/plugins.md AND in its
    # dedicated per-module guide in docs/libraries/<mod>.md or docs/plugins/<mod>.md.
    local doc_f upper_docs=""
    while IFS= read -r doc_f; do
        [ -n "$doc_f" ] || continue
        local base_doc
        base_doc="$(basename "$doc_f")"
        if [[ "$base_doc" =~ [A-Z] ]]; then
            upper_docs="${upper_docs} ${base_doc}"
        fi
    done < <(find "${MBF_HOME}/docs" -type f -name '*.md')
    assert_eq "" "${upper_docs# }" "All doc filenames under docs/ must be lowercase:${upper_docs}"

    local f fn mod_name guide_file missing="" missing_guide=""
    for f in "${MBF_HOME}/framework.sh" "${MBF_HOME}"/lib/*.sh "${MBF_HOME}"/plugins/*.sh; do
        mod_name="$(basename "$f" .sh)"
        if [[ "$f" == *"/plugins/"* ]]; then
            guide_file="${MBF_HOME}/docs/plugins/${mod_name}.md"
        else
            guide_file="${MBF_HOME}/docs/libraries/${mod_name}.md"
        fi
        assert_file_exists "$guide_file" "Missing detailed guide for module '${mod_name}': ${guide_file}"

        while IFS= read -r fn; do
            [ -z "$fn" ] && continue
            if ! grep -Fq "$fn" "${MBF_HOME}/docs/libraries.md" "${MBF_HOME}/docs/plugins.md"; then
                missing="${missing} ${fn}"
            fi
            if ! grep -Fq "$fn" "$guide_file"; then
                missing_guide="${missing_guide} ${fn}(${mod_name}.md)"
            fi
        done < <(grep -oE '^function[[:space:]]+mbf::[a-zA-Z0-9_:]+' "$f" | awk '{print $2}')
    done
    assert_eq "" "${missing# }" "Undocumented public mbf::* functions in index:${missing}"
    assert_eq "" "${missing_guide# }" "Undocumented public mbf::* functions in per-module guides:${missing_guide}"
}

run_test_suite "Installer, CLI & Public API Contract (bin/mbf, docs/)"
