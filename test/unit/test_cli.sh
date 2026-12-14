#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test_helper.sh"
source "${MBF_HOME}/framework.sh"
mbf::use exec

function test_cli_init_version_help_and_list() {
    local mbf_bin="${MBF_HOME}/bin/mbf"
    local init_path ver_out help_out list_out

    init_path="$(bash "$mbf_bin" --init)"
    assert_eq "${MBF_HOME}/framework.sh" "$init_path"

    ver_out="$(bash "$mbf_bin" version)"
    assert_contains "$ver_out" "mbf v1.0.0"

    # Bare `mbf` (no params) prints Core Commands (with `test` last) + dynamic Plugin Commands
    help_out="$(bash "$mbf_bin")"
    assert_contains "$help_out" "mbf — Micro Bash Framework CLI"
    assert_contains "$help_out" "Core Commands:"
    assert_contains "$help_out" "Plugin Commands:"
    assert_contains "$help_out" "mbf export"
    assert_contains "$help_out" "mbf ai ask"
    assert_contains "$help_out" "mbf deploy <script.sh>"
    assert_contains "$help_out" "mbf deploy login [user@host] [path]"
    assert_contains "$help_out" "mbf notify alert"

    local last_deploy_line
    last_deploy_line="$(printf '%s\n' "$help_out" | awk '/^  mbf deploy /{last=$0} END{print last}')"
    assert_contains "$last_deploy_line" "mbf deploy login [user@host] [path]"
    assert_not_contains "$help_out" "--version"
    assert_not_contains "$help_out" "--help"
    assert_not_contains "$help_out" "mbf ai detect"
    assert_not_contains "$help_out" "mbf notify webhook"

    # Verify `mbf test` is the last command in Core Commands
    local last_core_line
    last_core_line="$(printf '%s\n' "$help_out" | awk '/^Core Commands:/{in_c=1; next} /^Plugin Commands:/{in_c=0} in_c && /^  mbf /{last=$0} END{print last}')"
    assert_contains "$last_core_line" "mbf test [filter]"

    # Redundant flags (-v, --version, -h, --help) were removed
    local r_rc=0
    bash "$mbf_bin" --version >/dev/null 2>&1 || r_rc=$?
    assert_eq "1" "$r_rc" "--version duplicate should be rejected"
    r_rc=0
    bash "$mbf_bin" -h >/dev/null 2>&1 || r_rc=$?
    assert_eq "1" "$r_rc" "-h duplicate should be rejected"
    r_rc=0
    bash "$mbf_bin" update >/dev/null 2>&1 || r_rc=$?
    assert_eq "1" "$r_rc" "top-level update duplicate should be rejected (use mbf version update)"

    list_out="$(bash "$mbf_bin" list)"
    assert_contains "$list_out" "Core Libraries"
    assert_contains "$list_out" "Plugins"
    assert_contains "$list_out" "mbf::exec::run"

    local rc=0
    bash "$mbf_bin" unknown-subcmd >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc" "Unknown CLI command should return non-zero"
}

function test_cli_new_doctor_and_export_e2e() {
    local mbf_bin="${MBF_HOME}/bin/mbf"
    local work_dir new_script new_plugin exported_out
    mbf::exec::tmpdir work_dir
    new_script="${work_dir}/deploy.sh"
    new_plugin="${work_dir}/plugins/customops.sh"
    exported_out="${work_dir}/dist/deploy.sh"

    mkdir -p "${work_dir}/plugins"

    # Scaffold standard script and verify production-safe defaults
    bash "$mbf_bin" new "$new_script" >/dev/null
    assert_file_exists "$new_script"
    local script_content
    script_content="$(cat "$new_script")"
    assert_contains "$script_content" 'source "$(mbf --init)"'
    assert_contains "$script_content" "mbf::strict"
    assert_contains "$script_content" "MBF_DRYRUN"

    # Refuses to overwrite existing script
    local rc=0
    bash "$mbf_bin" new "$new_script" >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc"

    # Scaffold custom plugin and validate with `mbf doctor`
    bash "$mbf_bin" new --plugin "$new_plugin" >/dev/null
    assert_file_exists "$new_plugin"
    local doc_out
    doc_out="$(bash "$mbf_bin" doctor "$new_plugin")"
    assert_contains "$doc_out" "Detected mbf library/plugin: customops"
    assert_contains "$doc_out" "0 error(s), 0 warning(s)"

    # Export scaffolded script and run it in a clean environment (`env -i`)
    bash "$mbf_bin" export "$new_script" -o "$exported_out" >/dev/null
    assert_file_exists "$exported_out"
    local run_out
    run_out="$(env -i PATH="$PATH" HOME="${HOME:-/tmp}" bash "$exported_out" --dry-run 2>&1)"
    assert_contains "$run_out" "Starting deploy.sh..."

    # Test `mbf remote` agentless execution via local-passthrough ssh mock
    cat <<EOF > "${MBF_MOCK_BIN}/ssh"
#!/usr/bin/env bash
printf 'ssh %s\n' "\$*" >> "${MBF_MOCK_LOG}"
last="\${!#}"
env -i PATH="\$PATH" HOME="\${HOME:-/tmp}" bash -c "\$last"
EOF
    chmod +x "${MBF_MOCK_BIN}/ssh"
    local remote_out
    remote_out="$(bash "$mbf_bin" remote deploy@mock-host "$new_script" -- --dry-run 2>&1)"
    assert_contains "$remote_out" "Starting"
    assert_called_with "ssh" "deploy@mock-host bash -s -- --dry-run"

    # Test `mbf remote --self-remove` stages & deletes remote temp script after execution
    local remote_sr_out
    remote_sr_out="$(bash "$mbf_bin" remote --self-remove deploy@mock-host "$new_script" -- --dry-run 2>&1)"
    assert_contains "$remote_sr_out" "Starting"
    assert_called_with "ssh" "mbf.remote.XXXXXX"

    # Test `mbf remote <script.sh>` omits host and uses MBF_SSH_HOST in non-interactive mode
    : > "$MBF_MOCK_LOG"
    local remote_env_out
    remote_env_out="$(MBF_SSH_HOST="envuser@env-host" bash "$mbf_bin" remote "$new_script" -- --dry-run 2>&1)"
    assert_contains "$remote_env_out" "Starting"
    assert_called_with "ssh" "envuser@env-host bash -s -- --dry-run"

    # Test `mbf remote` Option A interactive fallback: initial check fails -> auto-prompts -> runs script
    local fake_ssh_home
    mbf::exec::tmpdir fake_ssh_home
    cat <<EOF > "${MBF_MOCK_BIN}/ssh"
#!/usr/bin/env bash
printf 'ssh %s\n' "\$*" >> "${MBF_MOCK_LOG}"
if [ -z "\${MBF_SSH_PASSWORD:-}" ] && [ -z "\${SSHPASS:-}" ]; then
    echo "Permission denied (publickey,password)." >&2
    exit 255
fi
last="\${!#}"
env -i PATH="\$PATH" HOME="\${HOME:-/tmp}" bash -c "\$last"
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
    local remote_prompt_out
    remote_prompt_out="$(HOME="$fake_ssh_home" CI="" MBF_SSH_FORCE_PROMPT=1 bash "$mbf_bin" remote 10.0.0.9 "$new_script" -- --dry-run 2>&1 <<'EOF'
ops
2222

PromptSecret99!
EOF
)"
    assert_contains "$remote_prompt_out" "prompting for SSH details"
    assert_contains "$remote_prompt_out" "Starting"
    assert_called_with "sshpass" "-e ssh"
    assert_called_with "ssh" "-p 2222 ops@10.0.0.9 bash -s -- --dry-run"
}

function test_cli_plugin_manager_and_api_version_check() {
    local mbf_bin="${MBF_HOME}/bin/mbf"
    local work_dir user_plugins plugin_src bad_api_plugin
    mbf::exec::tmpdir work_dir
    user_plugins="${work_dir}/user_plugins"
    plugin_src="${work_dir}/mycache.sh"
    bad_api_plugin="${work_dir}/future_plugin.sh"

    bash "$mbf_bin" new --plugin "$plugin_src" >/dev/null
    assert_contains "$(cat "$plugin_src")" "# @mbf-api: 1"

    export MBF_USER_DATA_DIR="${work_dir}/mbf_data"
    export MBF_USER_PLUGINS_DIR="$user_plugins"
    bash "$mbf_bin" plugin add "$plugin_src" >/dev/null
    assert_file_exists "${user_plugins}/mycache.sh"
    assert_file_exists "${MBF_USER_DATA_DIR}/.installed_plugins"

    local plist_out
    plist_out="$(bash "$mbf_bin" plugin list)"
    assert_contains "$plist_out" "Installed Plugin Packages"
    assert_contains "$plist_out" "mycache"

    # Verify user-installed plugin is auto-resolved by `mbf::use`
    local load_out
    load_out="$(bash -c "MBF_USER_PLUGINS_DIR='${user_plugins}' source '${MBF_HOME}/framework.sh'; mbf::use mycache; mbf::mycache::run test-target")"
    assert_contains "$load_out" "Running mycache on test-target"

    bash "$mbf_bin" plugin remove mycache >/dev/null
    assert_eq "no" "$([ -f "${user_plugins}/mycache.sh" ] && echo yes || echo no)"
    unset MBF_USER_DATA_DIR

    # Verify `mbf doctor` rejects incompatible future `# @mbf-api: 99`
    cat <<'EOF' > "$bad_api_plugin"
#!/usr/bin/env bash
# @mbf-module: futuremod
# @mbf-api: 99
function mbf::futuremod::run() {
    echo "future"
}
EOF
    local rc=0
    bash "$mbf_bin" doctor "$bad_api_plugin" >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc" "mbf doctor must fail when @mbf-api exceeds current MBF_API_VERSION"
    unset MBF_USER_PLUGINS_DIR

    # Verify dynamic `mbf ai` and `mbf notify` CLI plugins
    mock_cmd "agy" 0 "AI_ASK_OK"
    assert_eq "AI_ASK_OK" "$(bash "$mbf_bin" ai ask "Check health")"

    mock_cmd "curl" 0 "ok"
    MBF_SLACK_WEBHOOK="https://hooks.slack.com/services/T0/B0/X0" bash "$mbf_bin" notify alert "Deploy" "Live" >/dev/null
    assert_called_with "curl" "https://hooks.slack.com/services/T0/B0/X0"

    # Verify `mbf completion <bash|zsh>` and live `mbf __complete` dynamic completion
    local bash_comp zsh_comp comp_lvl1 comp_ai comp_deploy
    bash_comp="$(bash "$mbf_bin" completion bash)"
    assert_contains "$bash_comp" "_mbf_completions()"
    assert_contains "$bash_comp" "mbf __complete"
    assert_contains "$bash_comp" "complete -F _mbf_completions mbf"
    printf '%s\n' "$bash_comp" | bash -n

    comp_lvl1="$(bash "$mbf_bin" __complete 1 mbf "")"
    assert_contains "$comp_lvl1" "export"
    assert_contains "$comp_lvl1" "ai"
    assert_contains "$comp_lvl1" "deploy"
    assert_contains "$comp_lvl1" "notify"

    comp_ai="$(bash "$mbf_bin" __complete 2 mbf ai "")"
    assert_contains "$comp_ai" "ask"
    assert_contains "$comp_ai" "analyze"
    assert_contains "$comp_ai" "run"

    comp_deploy="$(bash "$mbf_bin" __complete 2 mbf deploy "r")"
    assert_contains "$comp_deploy" "run"
    assert_contains "$comp_deploy" "rollback"
    assert_contains "$comp_deploy" "releases"
    assert_contains "$(bash "$mbf_bin" __complete 2 mbf deploy "l")" "login"

    zsh_comp="$(bash "$mbf_bin" completion zsh)"
    assert_contains "$zsh_comp" "bashcompinit"

    rc=0
    bash "$mbf_bin" completion fish >/dev/null 2>&1 || rc=$?
    assert_eq "1" "$rc" "Unsupported completion shell should return 1"
}

run_test_suite "CLI End-to-End (bin/mbf)"
