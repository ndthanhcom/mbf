#!/usr/bin/env bash
# ==============================================================================
# mbf build tool: doctor
# Diagnostics & compliance validator for mbf scripts and custom libraries/plugins
# ==============================================================================

# Validate an mbf script or custom library/plugin file for compliance and export readiness
# Usage: mbf::doctor::run <script_or_plugin.sh>
function mbf::doctor::run() {
    local target="$1"
    if [ -z "$target" ] || [ ! -f "$target" ]; then
        mbf::log::error "mbf::doctor::run: file not found: '${target:-}'"
        return 1
    fi

    mbf::use template
    local script_dir base_name errors=0 warnings=0
    script_dir="$(cd "$(dirname "$target")" && pwd)"
    base_name="$(basename "$target")"
    # shellcheck disable=SC2034
    MBF_SCRIPT_DIR="$script_dir"

    printf '=== MBF Doctor Diagnostics: %s ===\n' "$target"

    # 0. Verify Bash syntax (`bash -n`)
    if ! bash -n "$target" 2>/dev/null; then
        mbf::log::error "Bash syntax error in $base_name (run 'bash -n $target' for details)"
        errors=$((errors + 1))
    fi

    # 1. Check if file is a custom library/plugin (`# @mbf-module:`)
    local mod_tag api_tag
    mod_tag="$(grep -m1 '^# @mbf-module:' "$target" 2>/dev/null | sed 's/^# @mbf-module:[[:space:]]*//' | tr -d '\r')"
    api_tag="$(grep -m1 '^# @mbf-api:' "$target" 2>/dev/null | sed 's/^# @mbf-api:[[:space:]]*//' | tr -d '\r')"

    if [ -n "$mod_tag" ]; then
        printf '[INFO] Detected mbf library/plugin: %s (api: %s)\n' "$mod_tag" "${api_tag:-1}"
        if [ -n "$api_tag" ]; then
            if [[ ! "$api_tag" =~ ^[0-9]+$ ]]; then
                mbf::log::error "Invalid '# @mbf-api: $api_tag' in $base_name (expected integer)"
                errors=$((errors + 1))
            elif [ "$api_tag" -gt "${MBF_API_VERSION:-1}" ]; then
                mbf::log::error "Library/plugin '$base_name' requires MBF API v${api_tag}, but current MBF supports API v${MBF_API_VERSION:-1}"
                errors=$((errors + 1))
            else
                printf '[OK]   # @mbf-api: %s (compatible with MBF API v%s)\n' "$api_tag" "${MBF_API_VERSION:-1}"
            fi
        fi

        # Check `# mbf:requires` dependencies
        local reqs req resolved_req
        reqs="$(grep -m1 '^# mbf:requires ' "$target" 2>/dev/null | sed 's/^# mbf:requires //')"
        for req in $reqs; do
            req="${req%$'\r'}"
            if resolved_req="$(_mbf_resolve_path "$req")"; then
                printf '[OK]   # mbf:requires %-12s -> %s\n' "$req" "$resolved_req"
            else
                mbf::log::error "Unresolved '# mbf:requires $req' in $base_name"
                errors=$((errors + 1))
            fi
        done

        # Check function naming convention (`*::${mod_tag}::*` or `_mbf_${mod_tag}_*`)
        local fn_name has_cli_fn=0
        while IFS= read -r fn_name; do
            [ -z "$fn_name" ] && continue
            if [[ "$fn_name" != *"::${mod_tag}::"* ]] && [[ "$fn_name" != "_mbf_${mod_tag}_"* ]]; then
                mbf::log::error "Function '$fn_name' violates library/plugin naming convention (expected 'mbf::${mod_tag}::<fn>' or '_mbf_${mod_tag}_<fn>')"
                errors=$((errors + 1))
            else
                printf '[OK]   Function convention: %s\n' "$fn_name"
                [ "$fn_name" == "mbf::${mod_tag}::cli" ] && has_cli_fn=1
            fi
        done < <(grep -E '^[[:space:]]*function[[:space:]]+[a-zA-Z0-9_:]+' "$target" | sed -E 's/^[[:space:]]*function[[:space:]]+([a-zA-Z0-9_:]+).*/\1/')

        # Validate optional CLI entrypoint (`mbf::<mod>::cli --helper`)
        if [ "$has_cli_fn" -eq 1 ]; then
            case "$mod_tag" in
                init|new|list|plugin|doctor|export|remote|version|test|completion|__complete)
                    mbf::log::error "CLI plugin name '$mod_tag' collides with reserved core 'mbf $mod_tag' command"
                    errors=$((errors + 1))
                    ;;
                *)
                    local helper_out=""
                    helper_out="$(
                        # shellcheck disable=SC1090,SC1091
                        MBF_NO_UPDATE_CHECK=1 MBF_PLUGIN_PATH="${script_dir}:${script_dir}/..${MBF_PLUGIN_PATH:+:${MBF_PLUGIN_PATH}}" source "${MBF_HOME}/framework.sh"
                        # shellcheck disable=SC1090
                        source "$target" && "mbf::${mod_tag}::cli" --helper 2>/dev/null
                    )" || true
                    if [ -n "$helper_out" ]; then
                        printf '[OK]   CLI plugin: mbf::%s::cli --helper\n' "$mod_tag"
                    else
                        mbf::log::error "mbf::${mod_tag}::cli --helper returned empty output (must print available CLI commands)"
                        errors=$((errors + 1))
                    fi
                    ;;
            esac
        fi
    fi

    # 2. Check `mbf::use` statements and resolve every library or plugin
    local line mods m resolved_mod
    while IFS= read -r line; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*mbf::use[[:space:]]+(.+)$ ]]; then
            mods="${BASH_REMATCH[1]%%#*}"
            for m in $mods; do
                m="${m//[\"\']/}"
                if resolved_mod="$(_mbf_resolve_path "$m")"; then
                    printf '[OK]   mbf::use %-18s -> %s\n' "$m" "$resolved_mod"
                else
                    mbf::log::error "Unresolved mbf::use library or plugin '$m' (MBF_PLUGIN_PATH='${MBF_PLUGIN_PATH:-}')"
                    errors=$((errors + 1))
                fi
            done
        fi
    done < "$target"

    # 3. Check `mbf::template::render` / `mbf::template::resolve` literal references
    local tpl_ref resolved_tpl
    while IFS= read -r line; do
        line="${line%$'\r'}"
        if [[ "$line" =~ mbf::template::(render|resolve)[[:space:]]+[\"\']([^\"\'\$\;[:space:]]+)[\"\'] ]]; then
            tpl_ref="${BASH_REMATCH[2]}"
            if resolved_tpl="$(mbf::template::resolve "$tpl_ref")"; then
                printf '[OK]   Template %-18s -> %s\n' "$tpl_ref" "$resolved_tpl"
            else
                mbf::log::error "Unresolved template '$tpl_ref' (MBF_TEMPLATE_PATH='${MBF_TEMPLATE_PATH:-}')"
                errors=$((errors + 1))
            fi
        fi
    done < "$target"

    # 4. Check for non-standard function declarations (missing `function` keyword needed by exporter)
    if grep -Eq '^[[:space:]]*[a-zA-Z0-9_:]+[[:space:]]*\(\)[[:space:]]*\{' "$target"; then
        mbf::log::warn "Found function declared without 'function' keyword in $base_name (use 'function name() {' for exporter compatibility)"
        warnings=$((warnings + 1))
    fi

    printf '=== Summary: %d error(s), %d warning(s) ===\n' "$errors" "$warnings"
    [ "$errors" -eq 0 ]
}
