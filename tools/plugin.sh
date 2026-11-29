#!/usr/bin/env bash
# ==============================================================================
# mbf tool: plugin
# Manifest-driven & local-directory plugin, library & script package manager
#
# Tracks installed packages in `${MBF_USER_DATA_DIR}/.installed_plugins`, supports
# both `README.md` manifest tables (`libs`, `plugins`, `templates`, `scripts`) and
# zero-manifest local directories, enforces MBF semver compatibility (`mbf-compat`),
# and automatically detects & reports CLI plugins (`mbf::<mod>::cli --helper`).
# ==============================================================================

function _mbf_plugin_data_dir() {
    printf '%s\n' "${MBF_USER_DATA_DIR:-${XDG_DATA_HOME:-${HOME:-/tmp}/.local/share}/mbf}"
}

function _mbf_plugin_plugins_dir() {
    local d
    d="$(_mbf_plugin_data_dir)"
    printf '%s\n' "${MBF_USER_PLUGINS_DIR:-${d}/plugins}"
}

function _mbf_plugin_libs_dir() {
    local d
    d="$(_mbf_plugin_data_dir)"
    printf '%s/lib\n' "$d"
}

function _mbf_plugin_registry_file() {
    local d
    d="$(_mbf_plugin_data_dir)"
    printf '%s/.installed_plugins\n' "$d"
}

function _mbf_plugin_is_reserved_cmd() {
    case "$1" in
        init|new|list|plugin|doctor|export|remote|version|test|completion|__complete)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Validate a safe package/plugin identifier (no slashes, `..`, or `|`)
function _mbf_plugin_safe_name() {
    local name="${1:-}"
    [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$name" != *".."* ]]
}

# Validate a safe relative path inside a plugin repo (no leading `/`, `..` segments, or `|`)
function _mbf_plugin_safe_relpath() {
    local p="${1:-}"
    [[ -n "$p" && "$p" != /* && "/${p}/" != *"/../"* && "$p" != *"|"* ]]
}

# Inspect an installed plugin `.sh` file for `function mbf::<mod>::cli` and display injected CLI commands
function _mbf_plugin_report_cli() {
    local file_path="$1"
    local mod_name
    mod_name="$(basename "$file_path" .sh)"
    if ! grep -Eq "^[[:space:]]*function[[:space:]]+mbf::${mod_name}::cli[[:space:]]*(\(\))?[[:space:]]*\{" "$file_path" 2>/dev/null; then
        return 0
    fi
    if _mbf_plugin_is_reserved_cmd "$mod_name"; then
        mbf::log::warn "Plugin '${mod_name}' defines mbf::${mod_name}::cli, which collides with core 'mbf ${mod_name}' (core command takes precedence)"
        return 0
    fi

    local data_dir plugins_dir cli_help
    data_dir="$(_mbf_plugin_data_dir)"
    plugins_dir="$(_mbf_plugin_plugins_dir)"
    cli_help="$(
        # shellcheck disable=SC1091
        MBF_NO_UPDATE_CHECK=1 MBF_USER_DATA_DIR="$data_dir" MBF_USER_PLUGINS_DIR="$plugins_dir" source "${MBF_HOME}/framework.sh"
        mbf::use "$mod_name" 2>/dev/null && "mbf::${mod_name}::cli" --helper 2>/dev/null
    )" || true
    if [ -n "$cli_help" ]; then
        mbf::log::info "Injected CLI commands for 'mbf ${mod_name}':"
        printf '%s\n' "$cli_help"
    fi
}

# Normalize plugin source:
#   - Local file or directory -> absolute path
#   - `github.com/<owner>/<repo>` -> `https://github.com/<owner>/<repo>.git`
#   - Full git/https/ssh URLs -> preserved as-is
function _mbf_plugin_normalize_source() {
    local raw="$1"
    if [ -d "$raw" ]; then
        (cd "$raw" && pwd)
        return 0
    elif [ -f "$raw" ]; then
        local dir base
        dir="$(cd "$(dirname "$raw")" && pwd)"
        base="$(basename "$raw")"
        printf '%s/%s\n' "$dir" "$base"
        return 0
    fi

    local clean="${raw%/}"
    if [[ "$clean" == github.com/* ]]; then
        clean="${clean%.git}"
        printf 'https://%s.git\n' "$clean"
        return 0
    fi
    printf '%s\n' "$clean"
}

# Return 0 if semantic version `$1` satisfies all constraints in `$2`
# Supports: `>=1.0.0 <=1.2.9`, `v1.0.0 - v1.2.9`, `1.0.0..1.2.9`, `>=1.0.0`, `<2.0.0`, `==1.0.0`, `1.0.0`
function _mbf_plugin_check_compat() {
    local cur="${1#v}"
    local expr="${2:-}"
    [ -z "$expr" ] || [ "$expr" == "*" ] && return 0

    if [[ "$expr" =~ ^[[:space:]]*v?([0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*(-|\.\.)[[:space:]]*v?([0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$ ]]; then
        expr=">=${BASH_REMATCH[1]} <=${BASH_REMATCH[3]}"
    fi

    local tok op ver
    for tok in $expr; do
        if [[ "$tok" == ">="* ]]; then
            op=">="; ver="${tok#>=}"
        elif [[ "$tok" == "<="* ]]; then
            op="<="; ver="${tok#<=}"
        elif [[ "$tok" == "=="* ]]; then
            op="=="; ver="${tok#==}"
        elif [[ "$tok" == ">"* ]]; then
            op=">"; ver="${tok#>}"
        elif [[ "$tok" == "<"* ]]; then
            op="<"; ver="${tok#<}"
        elif [[ "$tok" == "="* ]]; then
            op="=="; ver="${tok#=}"
        else
            op="=="; ver="$tok"
        fi
        ver="${ver#v}"

        case "$op" in
            ">=")
                [ "$cur" == "$ver" ] || _mbf_version_gt "$cur" "$ver" || return 1
                ;;
            "<=")
                [ "$cur" == "$ver" ] || _mbf_version_gt "$ver" "$cur" || return 1
                ;;
            ">")
                _mbf_version_gt "$cur" "$ver" || return 1
                ;;
            "<")
                _mbf_version_gt "$ver" "$cur" || return 1
                ;;
            "==")
                [ "$cur" == "$ver" ] || return 1
                ;;
        esac
    done
    return 0
}

# Parse the Markdown manifest table from `<readme_file>` into `key=value` lines.
function _mbf_plugin_parse_manifest() {
    local readme="$1"
    [ -r "$readme" ] || return 1

    awk '
        function trim(s) {
            sub(/^[ \t\r]+/, "", s)
            sub(/[ \t\r]+$/, "", s)
            return s
        }
        function clean(s) {
            s = trim(s)
            gsub(/\*\*/, "", s)
            gsub(/`/, "", s)
            return trim(s)
        }
        /<!-- *mbf:manifest:start *-->/ { has_markers = 1; in_block = 1; next }
        /<!-- *mbf:manifest:end *-->/   { in_block = 0; exit }
        {
            lines[++n] = $0
            if (in_block) {
                block[++bn] = $0
            }
        }
        END {
            if (has_markers) {
                for (i = 1; i <= bn; i++) {
                    line = block[i]
                    if (line !~ /^\|/) continue
                    cnt = split(line, cols, "|")
                    if (cnt < 3) continue
                    k = tolower(clean(cols[2]))
                    v = clean(cols[3])
                    if (k == "" || k == "field" || k ~ /^-+$/) continue
                    if (v == "-" || v == "none" || v == "(none)") v = ""
                    print k "=" v
                }
            } else {
                in_tbl = 0
                for (i = 1; i <= n; i++) {
                    line = lines[i]
                    if (line ~ /^\|/) {
                        in_tbl = 1
                        cnt = split(line, cols, "|")
                        if (cnt < 3) continue
                        k = tolower(clean(cols[2]))
                        v = clean(cols[3])
                        if (k == "" || k == "field" || k ~ /^-+$/) continue
                        if (v == "-" || v == "none" || v == "(none)") v = ""
                        print k "=" v
                    } else if (in_tbl) {
                        break
                    }
                }
            }
        }
    ' "$readme"
}

# Write or update a single package entry in `.installed_plugins`
function _mbf_plugin_registry_set() {
    local reg_file="$1" name="$2" ver="$3" src="$4" compat="$5" plugins_csv="$6" tpls_csv="$7" scripts_csv="$8" libs_csv="${9:-}"
    local ts
    ts="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    mkdir -p "$(dirname "$reg_file")"

    local existing=""
    if [ -f "$reg_file" ]; then
        existing="$(MBF_N="$name" awk -F'|' '$0 ~ /^#/ || $1 != ENVIRON["MBF_N"] { print }' "$reg_file")"
    fi
    local tmp_reg
    tmp_reg="$(mktemp "${reg_file}.tmp.XXXXXX")" || return 1
    {
        if [ -n "$existing" ]; then
            printf '%s\n' "$existing"
        else
            printf '# name|version|source|mbf_compat|plugins|templates|scripts|installed_at|libs\n'
        fi
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$name" "$ver" "$src" "$compat" "$plugins_csv" "$tpls_csv" "$scripts_csv" "$ts" "$libs_csv"
    } > "$tmp_reg" && mv -f "$tmp_reg" "$reg_file"
}

# Remove a package entry from `.installed_plugins`
function _mbf_plugin_registry_del() {
    local reg_file="$1" name="$2"
    [ -f "$reg_file" ] || return 0
    local tmp_reg
    tmp_reg="$(mktemp "${reg_file}.tmp.XXXXXX")" || return 1
    MBF_N="$name" awk -F'|' '$0 ~ /^#/ || $1 != ENVIRON["MBF_N"] { print }' "$reg_file" > "$tmp_reg" \
        && mv -f "$tmp_reg" "$reg_file"
}

# Auto-discover libs, plugins, templates, and scripts in a zero-manifest local directory
function _mbf_plugin_autodiscover_dir() {
    local repo_dir="$1"
    local f rel
    for f in "${repo_dir}/lib"/*.sh; do
        [ -f "$f" ] || continue
        rel="lib/$(basename "$f")"
        p_libs="${p_libs:+${p_libs},}${rel}"
    done
    for f in "${repo_dir}/plugins"/*.sh; do
        [ -f "$f" ] || continue
        rel="plugins/$(basename "$f")"
        p_plugins="${p_plugins:+${p_plugins},}${rel}"
    done
    for f in "${repo_dir}"/*.sh; do
        [ -f "$f" ] || continue
        rel="$(basename "$f")"
        if grep -q '^# @mbf-module:' "$f" 2>/dev/null; then
            p_plugins="${p_plugins:+${p_plugins},}${rel}"
        else
            p_scripts="${p_scripts:+${p_scripts},}${rel}"
        fi
    done
    if [ -d "${repo_dir}/templates" ]; then
        p_tpls="templates"
    fi
}

# Install libs, plugins, templates, and scripts from `<repo_dir>` (manifest or local auto-discovery)
function _mbf_plugin_install_from_dir() {
    local repo_dir="$1"
    local orig_source="$2"
    local force="${3:-0}"
    local is_local_dir="${4:-0}"
    local name_override="${5:-}"
    local readme="${repo_dir}/README.md"

    local p_name="" p_ver="" p_compat="" p_api="1" p_libs="" p_plugins="" p_tpls="" p_scripts="" p_reqs="" p_sysdeps=""
    if [ -r "$readme" ]; then
        local kv k v
        while IFS= read -r kv; do
            [ -n "$kv" ] || continue
            k="${kv%%=*}"
            v="${kv#*=}"
            case "$k" in
                name)         p_name="$v" ;;
                version)      p_ver="$v" ;;
                mbf-compat)   p_compat="$v" ;;
                mbf-api)      p_api="$v" ;;
                libs|lib)     p_libs="$v" ;;
                plugins)      p_plugins="$v" ;;
                templates)    p_tpls="$v" ;;
                scripts)      p_scripts="$v" ;;
                requires)     p_reqs="$v" ;;
                system-deps)  p_sysdeps="$v" ;;
            esac
        done < <(_mbf_plugin_parse_manifest "$readme")
    fi

    # Local directory without a README.md manifest: auto-discover lib/, plugins/, *.sh, and templates/
    if [ "$is_local_dir" -eq 1 ] && [ -z "$p_name" ]; then
        p_name="${name_override:-$(basename "$repo_dir")}"
        p_ver="${p_ver:-local}"
        p_compat="${p_compat:-*}"
        _mbf_plugin_autodiscover_dir "$repo_dir"
        if [ -z "$p_libs" ] && [ -z "$p_plugins" ] && [ -z "$p_scripts" ] && [ -z "$p_tpls" ]; then
            mbf::log::error "No MBF libraries, plugins, templates, or scripts found in local directory: $repo_dir"
            return 1
        fi
    elif [ ! -r "$readme" ]; then
        mbf::log::error "Plugin repository is missing README.md manifest: $repo_dir"
        return 1
    else
        [ -n "$name_override" ] && p_name="$name_override"
        local missing=""
        [ -z "$p_name" ]    && missing="${missing} name"
        [ -z "$p_ver" ]     && missing="${missing} version"
        [ -z "$p_compat" ]  && missing="${missing} mbf-compat"
        [ -z "$p_libs" ] && [ -z "$p_plugins" ] && [ -z "$p_scripts" ] && missing="${missing} libs/plugins/scripts"
        if [ -n "$missing" ]; then
            mbf::log::error "README.md manifest in '${repo_dir}' is missing mandatory field(s):${missing}"
            return 1
        fi
    fi

    # Check MBF semver range compatibility
    if ! _mbf_plugin_check_compat "${MBF_VERSION:-1.0.0}" "$p_compat"; then
        if [ "$force" -eq 1 ]; then
            mbf::log::warn "Forcing install of '${p_name}' despite MBF version mismatch (requires '${p_compat}', current: v${MBF_VERSION:-1.0.0})"
        else
            mbf::log::error "Plugin '${p_name}' (v${p_ver}) requires MBF ${p_compat}, but current MBF is v${MBF_VERSION:-1.0.0}. Run 'mbf version change <tag>' or pass --force."
            return 1
        fi
    fi

    # Check MBF API version
    if [ -n "$p_api" ] && [[ "$p_api" =~ ^[0-9]+$ ]] && [ "$p_api" -gt "${MBF_API_VERSION:-1}" ]; then
        if [ "$force" -eq 0 ]; then
            mbf::log::error "Plugin '${p_name}' requires MBF API v${p_api}, but current MBF supports API v${MBF_API_VERSION:-1}."
            return 1
        fi
    fi

    # Warn on missing optional system-deps
    local dep
    for dep in ${p_sysdeps//,/ }; do
        [ -n "$dep" ] || continue
        if ! command -v "$dep" >/dev/null 2>&1; then
            mbf::log::warn "Plugin '${p_name}' recommends system binary '${dep}' (not found in PATH)"
        fi
    done

    # Check required MBF modules
    local req
    for req in ${p_reqs//,/ }; do
        [ -n "$req" ] || continue
        if ! _mbf_resolve_path "$req" >/dev/null 2>&1; then
            mbf::log::warn "Plugin '${p_name}' declares requires '${req}' (not currently resolved)"
        fi
    done

    local data_dir libs_dir plugins_dir tpls_dir repos_dir reg_file
    data_dir="$(_mbf_plugin_data_dir)"
    libs_dir="$(_mbf_plugin_libs_dir)"
    plugins_dir="$(_mbf_plugin_plugins_dir)"
    tpls_dir="${data_dir}/templates"
    repos_dir="${data_dir}/repos"
    reg_file="$(_mbf_plugin_registry_file)"

    # Security: validate package name and every manifest path before mutating user directories
    if ! _mbf_plugin_safe_name "$p_name"; then
        mbf::log::error "Invalid plugin package name '${p_name}' (must match [a-zA-Z0-9][a-zA-Z0-9._-]* without '..')"
        return 1
    fi
    local chk_p
    for chk_p in ${p_libs//,/ } ${p_plugins//,/ } ${p_tpls//,/ } ${p_scripts//,/ }; do
        [ -n "$chk_p" ] || continue
        if ! _mbf_plugin_safe_relpath "$chk_p"; then
            mbf::log::error "Unsafe manifest path '${chk_p}' in '${p_name}' (must be relative without '..' or '|')"
            return 1
        fi
    done

    # shellcheck disable=SC1091
    source "${MBF_HOME}/tools/doctor.sh"

    # Transactional pre-flight: validate ALL declared libs, plugins, and scripts BEFORE mutating user dirs
    local lf src_lf pf src_pf sf
    for lf in ${p_libs//,/ }; do
        [ -n "$lf" ] || continue
        src_lf="${repo_dir}/${lf}"
        if [ ! -f "$src_lf" ]; then
            mbf::log::error "Manifest declared library '${lf}', but file not found in ${repo_dir}"
            return 1
        fi
        if ! MBF_PLUGIN_PATH="${repo_dir}/lib:${repo_dir}/plugins:${repo_dir}${MBF_PLUGIN_PATH:+:${MBF_PLUGIN_PATH}}" \
             MBF_TEMPLATE_PATH="${repo_dir}/templates${MBF_TEMPLATE_PATH:+:${MBF_TEMPLATE_PATH}}" \
             mbf::doctor::run "$src_lf"; then
            return 1
        fi
    done
    for pf in ${p_plugins//,/ }; do
        [ -n "$pf" ] || continue
        src_pf="${repo_dir}/${pf}"
        if [ ! -f "$src_pf" ]; then
            mbf::log::error "Manifest declared plugin '${pf}', but file not found in ${repo_dir}"
            return 1
        fi
        if ! MBF_PLUGIN_PATH="${repo_dir}/plugins:${repo_dir}/lib:${repo_dir}${MBF_PLUGIN_PATH:+:${MBF_PLUGIN_PATH}}" \
             MBF_TEMPLATE_PATH="${repo_dir}/templates${MBF_TEMPLATE_PATH:+:${MBF_TEMPLATE_PATH}}" \
             mbf::doctor::run "$src_pf"; then
            return 1
        fi
    done
    for sf in ${p_scripts//,/ }; do
        [ -n "$sf" ] || continue
        if [ ! -f "${repo_dir}/${sf}" ]; then
            mbf::log::error "Manifest declared script '${sf}', but file not found in ${repo_dir}"
            return 1
        fi
    done

    mkdir -p "$plugins_dir" "$repos_dir" || return 1

    # Install optional templates
    local installed_tpls="" tf src_tf rel_tf
    for tf in ${p_tpls//,/ }; do
        [ -n "$tf" ] || continue
        src_tf="${repo_dir}/${tf%/}"
        if [ -d "$src_tf" ]; then
            mkdir -p "$tpls_dir"
            cp -R "${src_tf}/." "$tpls_dir/" 2>/dev/null || true
            while IFS= read -r -d '' rel_tf; do
                [ -n "$rel_tf" ] || continue
                rel_tf="${rel_tf#"${src_tf}/"}"
                installed_tpls="${installed_tpls:+${installed_tpls},}${rel_tf}"
            done < <(_mbf_find_sorted "$src_tf" -type f)
        elif [ -f "$src_tf" ]; then
            mkdir -p "$tpls_dir"
            cp "$src_tf" "${tpls_dir}/$(basename "$src_tf")"
            installed_tpls="${installed_tpls:+${installed_tpls},}$(basename "$src_tf")"
        fi
    done

    # Install validated 3rd-party library files (`libs`)
    local installed_libs="" base_lf dst_lf
    for lf in ${p_libs//,/ }; do
        [ -n "$lf" ] || continue
        src_lf="${repo_dir}/${lf}"
        mkdir -p "$libs_dir" || return 1
        base_lf="$(basename "$src_lf")"
        dst_lf="${libs_dir}/${base_lf}"
        cp "$src_lf" "$dst_lf" || return 1
        installed_libs="${installed_libs:+${installed_libs},}${base_lf}"
    done

    # Install validated plugin files (`plugins`)
    local installed_plugins="" base_pf dst_pf
    local -a installed_plugin_paths=()
    for pf in ${p_plugins//,/ }; do
        [ -n "$pf" ] || continue
        src_pf="${repo_dir}/${pf}"
        base_pf="$(basename "$src_pf")"
        dst_pf="${plugins_dir}/${base_pf}"
        cp "$src_pf" "$dst_pf" || return 1
        installed_plugins="${installed_plugins:+${installed_plugins},}${base_pf}"
        installed_plugin_paths+=("$dst_pf")
    done

    # Mark validated scripts executable
    local installed_scripts=""
    for sf in ${p_scripts//,/ }; do
        [ -n "$sf" ] || continue
        chmod +x "${repo_dir}/${sf}" 2>/dev/null || true
        installed_scripts="${installed_scripts:+${installed_scripts},}${sf}"
    done

    # Store package snapshot in `${data_dir}/repos/${p_name}` (strip `.git` for local source dirs
    # so `mbf plugin update` re-syncs from the live local directory `$orig_source`)
    local target_repo="${repos_dir}/${p_name}"
    if [ "$repo_dir" != "$target_repo" ]; then
        rm -rf "$target_repo"
        cp -R "$repo_dir" "$target_repo"
        if [ "$is_local_dir" -eq 1 ]; then
            rm -rf "${target_repo}/.git"
        fi
    fi

    # Prune stale libs/plugins/templates removed since the previous install of `$p_name`
    if [ -f "$reg_file" ]; then
        local prev_row
        prev_row="$(MBF_N="$p_name" awk -F'|' '$0 !~ /^#/ && $1 == ENVIRON["MBF_N"] { print; exit }' "$reg_file")"
        if [ -n "$prev_row" ]; then
            # shellcheck disable=SC2034
            local _pn _pv _ps _pc old_pls old_tpls _os _ot old_lbs old_item
            IFS='|' read -r _pn _pv _ps _pc old_pls old_tpls _os _ot old_lbs <<< "$prev_row"
            for old_item in ${old_lbs//,/ }; do
                [ -n "$old_item" ] && [[ ",${installed_libs}," != *",${old_item},"* ]] && rm -f "${libs_dir}/${old_item}"
            done
            for old_item in ${old_pls//,/ }; do
                [ -n "$old_item" ] && [[ ",${installed_plugins}," != *",${old_item},"* ]] && rm -f "${plugins_dir}/${old_item}"
            done
            for old_item in ${old_tpls//,/ }; do
                [ -n "$old_item" ] && [[ ",${installed_tpls}," != *",${old_item},"* ]] && rm -f "${tpls_dir}/${old_item}"
            done
        fi
    fi

    _mbf_plugin_registry_set "$reg_file" "$p_name" "$p_ver" "$orig_source" "$p_compat" \
        "$installed_plugins" "$installed_tpls" "$installed_scripts" "$installed_libs"

    mbf::log::ok "Installed '${p_name}' v${p_ver} (compat: ${p_compat})${installed_libs:+ [libs: ${installed_libs}]}${installed_plugins:+ [plugins: ${installed_plugins}]}${installed_scripts:+ [scripts: ${installed_scripts}]}"

    local p_path
    for p_path in ${installed_plugin_paths[@]+"${installed_plugin_paths[@]}"}; do
        _mbf_plugin_report_cli "$p_path"
    done
    return 0
}

# Install a plugin/library package from a local `.sh` file, local directory, or Git/GitHub URL
# Usage: mbf::plugin::add <github.com/owner/repo | url | dir | file.sh> [name] [--ref <tag>] [--force]
function mbf::plugin::add() {
    local raw_src="" ref="" force=0 name_override=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --ref)
                [ $# -ge 2 ] || { mbf::log::error "mbf plugin add: --ref requires a branch or tag"; return 1; }
                ref="$2"; shift 2
                ;;
            --force) force=1; shift 1 ;;
            *)
                if [ -z "$raw_src" ]; then
                    raw_src="$1"
                elif [ -z "$name_override" ]; then
                    name_override="$1"
                fi
                shift 1
                ;;
        esac
    done

    if [ -z "$raw_src" ]; then
        mbf::log::error "Usage: mbf plugin add <github.com/owner/repo | git_url | dir | file.sh> [--ref <tag>] [--force]"
        return 1
    fi

    local norm_src
    norm_src="$(_mbf_plugin_normalize_source "$raw_src")"

    # Case 1: Single standalone `.sh` plugin file
    if [ -f "$norm_src" ]; then
        local plugins_dir reg_file dst_name dst
        plugins_dir="$(_mbf_plugin_plugins_dir)"
        reg_file="$(_mbf_plugin_registry_file)"

        dst_name="${name_override:-$(basename "$norm_src" .sh)}"
        dst_name="${dst_name%.sh}"
        if ! _mbf_plugin_safe_name "$dst_name"; then
            mbf::log::error "Invalid plugin name '${dst_name}'"
            return 1
        fi

        # Validate BEFORE copying so a failing doctor check never overwrites/deletes an existing plugin
        # shellcheck disable=SC1091
        source "${MBF_HOME}/tools/doctor.sh"
        if ! mbf::doctor::run "$norm_src"; then
            return 1
        fi

        mkdir -p "$plugins_dir" || return 1
        dst="${plugins_dir}/${dst_name}.sh"
        cp "$norm_src" "$dst" || return 1
        _mbf_plugin_registry_set "$reg_file" "$dst_name" "local" "$norm_src" "*" "${dst_name}.sh" "" "" ""
        mbf::log::ok "Installed user plugin '${dst_name}' -> $dst"
        _mbf_plugin_report_cli "$dst"
        return 0
    fi

    # Case 2: Local plugin/library directory (with README.md manifest OR zero-manifest auto-discovery)
    if [ -d "$norm_src" ]; then
        _mbf_plugin_install_from_dir "$norm_src" "$norm_src" "$force" 1 "$name_override"
        return $?
    fi

    # Case 3: Remote Git / GitHub repository
    mbf::use exec
    local tmp_repo
    mbf::exec::tmpdir tmp_repo || return 1
    local -a clone_cmd=(git clone --depth 1)
    [ -n "$ref" ] && clone_cmd+=(--branch "$ref")
    clone_cmd+=("$norm_src" "$tmp_repo")

    mbf::log::info "Cloning plugin repository: $norm_src"
    if ! "${clone_cmd[@]}"; then
        mbf::log::error "Failed to clone plugin repository: $norm_src"
        return 1
    fi

    _mbf_plugin_install_from_dir "$tmp_repo" "$norm_src" "$force" 0 "$name_override"
}

# List tracked installed packages from `.installed_plugins` and built-in plugins
function mbf::plugin::list() {
    local reg_file plugins_dir
    reg_file="$(_mbf_plugin_registry_file)"
    plugins_dir="$(_mbf_plugin_plugins_dir)"

    printf 'Installed Plugin Packages (%s):\n' "$reg_file"
    if [ -f "$reg_file" ] && grep -qv '^#' "$reg_file"; then
        printf '  %-20s %-9s %-18s %-24s %s\n' "NAME" "VERSION" "MBF-COMPAT" "MODULES" "SOURCE"
        # shellcheck disable=SC2034
        local name ver src compat pls tpls scs ts lbs mod_summary pf p_mod
        while IFS='|' read -r name ver src compat pls tpls scs ts lbs; do
            [[ -z "$name" || "$name" == \#* ]] && continue
            mod_summary="${pls:-${lbs:-$scs}}"
            [ -n "$pls" ] && [ -n "$lbs" ] && mod_summary="${lbs},${pls}"
            for pf in ${pls//,/ }; do
                [ -n "$pf" ] || continue
                p_mod="$(basename "$pf" .sh)"
                if [ -f "${plugins_dir}/${pf}" ] && grep -Eq "^[[:space:]]*function[[:space:]]+mbf::${p_mod}::cli[[:space:]]*(\(\))?[[:space:]]*\{" "${plugins_dir}/${pf}" 2>/dev/null; then
                    mod_summary="${mod_summary} [cli]"
                    break
                fi
            done
            printf '  %-20s %-9s %-18s %-24s %s\n' "$name" "$ver" "$compat" "$mod_summary" "$src"
        done < "$reg_file"
        printf '\n'
    elif [ -d "$plugins_dir" ] && compgen -G "${plugins_dir}/*.sh" >/dev/null 2>&1; then
        printf '  (untracked files in %s)\n\n' "$plugins_dir"
    else
        printf '  (none installed — use: mbf plugin add <github.com/owner/repo | ./local-dir>)\n\n'
    fi

    if declare -F _mbf_list_dir >/dev/null 2>&1; then
        _mbf_list_dir "Built-in Plugins" "${MBF_HOME}/plugins"
    fi
}

# Update one or all installed packages tracked in `.installed_plugins`
# Usage: mbf::plugin::update [name] [--force]
function mbf::plugin::update() {
    local target_name="" force=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) force=1; shift 1 ;;
            *)       [ -z "$target_name" ] && target_name="$1"; shift 1 ;;
        esac
    done

    local reg_file data_dir
    reg_file="$(_mbf_plugin_registry_file)"
    data_dir="$(_mbf_plugin_data_dir)"
    if [ ! -f "$reg_file" ]; then
        mbf::log::warn "No installed plugins found in $reg_file"
        return 0
    fi

    local updated=0 rc=0
    local -a rows=()
    local rline
    while IFS= read -r rline; do
        [[ -z "$rline" || "$rline" == \#* ]] && continue
        rows+=("$rline")
    done < "$reg_file"

    # shellcheck disable=SC2034
    local name ver src compat pls tpls scs ts lbs
    for rline in ${rows[@]+"${rows[@]}"}; do
        IFS='|' read -r name ver src compat pls tpls scs ts lbs <<< "$rline"
        if [ -n "$target_name" ] && [ "$name" != "$target_name" ]; then
            continue
        fi
        local repo_dir="${data_dir}/repos/${name}"
        if [ -d "${repo_dir}/.git" ]; then
            if ! git -C "$repo_dir" symbolic-ref -q HEAD >/dev/null 2>&1; then
                mbf::log::warn "Plugin '${name}' is pinned to a detached ref; re-run 'mbf plugin add ${src}' to change ref or track default branch."
                updated=$((updated + 1))
                continue
            fi
            mbf::log::info "Updating plugin '${name}' from ${src}..."
            if git -C "$repo_dir" pull --ff-only; then
                _mbf_plugin_install_from_dir "$repo_dir" "$src" "$force" 0 "$name" || rc=1
                updated=$((updated + 1))
            else
                mbf::log::error "Failed to git pull plugin '${name}'"
                rc=1
            fi
        elif [ -d "$src" ]; then
            mbf::log::info "Refreshing local plugin '${name}' from ${src}..."
            _mbf_plugin_install_from_dir "$src" "$src" "$force" 1 "$name" || rc=1
            updated=$((updated + 1))
        elif [ -f "$src" ]; then
            mbf::log::info "Refreshing single-file plugin '${name}' from ${src}..."
            mbf::plugin::add "$src" "$name" || rc=1
            updated=$((updated + 1))
        else
            mbf::log::warn "Skipping missing local plugin source '${name}' (${src})"
        fi
    done

    if [ -n "$target_name" ] && [ "$updated" -eq 0 ]; then
        mbf::log::error "Installed plugin '${target_name}' not found in $reg_file"
        return 1
    fi
    return "$rc"
}

# Remove an installed package (and all its owned libs, plugins, templates, and snapshot)
# Usage: mbf::plugin::remove <name>
function mbf::plugin::remove() {
    local target="${1:-}"
    if [ -z "$target" ]; then
        mbf::log::error "Usage: mbf plugin remove <plugin_or_package_name>"
        return 1
    fi
    target="${target%.sh}"

    local reg_file data_dir libs_dir plugins_dir tpls_dir
    reg_file="$(_mbf_plugin_registry_file)"
    data_dir="$(_mbf_plugin_data_dir)"
    libs_dir="$(_mbf_plugin_libs_dir)"
    plugins_dir="$(_mbf_plugin_plugins_dir)"
    tpls_dir="${data_dir}/templates"

    if [ -f "$reg_file" ]; then
        local row
        row="$(MBF_N="$target" awk -F'|' '$0 !~ /^#/ && $1 == ENVIRON["MBF_N"] { print; exit }' "$reg_file")"
        if [ -n "$row" ]; then
            # shellcheck disable=SC2034
            local name ver src compat pls tpls scs ts lbs
            IFS='|' read -r name ver src compat pls tpls scs ts lbs <<< "$row"

            local lf pf tf
            for lf in ${lbs//,/ }; do
                [ -n "$lf" ] && rm -f "${libs_dir}/${lf}"
            done
            for pf in ${pls//,/ }; do
                [ -n "$pf" ] && rm -f "${plugins_dir}/${pf}"
            done
            for tf in ${tpls//,/ }; do
                [ -n "$tf" ] && rm -f "${tpls_dir}/${tf}"
            done
            rm -rf "${data_dir}/repos/${name}"
            _mbf_plugin_registry_del "$reg_file" "$name"
            mbf::log::ok "Removed installed plugin package '${name}'"
            return 0
        fi
    fi

    if [ -f "${plugins_dir}/${target}.sh" ]; then
        rm -f "${plugins_dir}/${target}.sh"
        mbf::log::ok "Removed user plugin '${target}'"
        return 0
    fi
    if [ -f "${libs_dir}/${target}.sh" ]; then
        rm -f "${libs_dir}/${target}.sh"
        mbf::log::ok "Removed user library '${target}'"
        return 0
    fi

    mbf::log::error "mbf plugin remove: '${target}' not found in ${reg_file} or ${plugins_dir}"
    return 1
}

# Run an extended script bundled in an installed plugin repository
# Usage: mbf::plugin::run <package_name> <script_name> [args...]
function mbf::plugin::run() {
    local pkg="${1:-}"
    local script="${2:-}"
    shift 2 2>/dev/null || true

    if [ -z "$pkg" ] || [ -z "$script" ]; then
        mbf::log::error "Usage: mbf plugin run <package_name> <script.sh> [args...]"
        return 1
    fi
    if ! _mbf_plugin_safe_name "$pkg" || ! _mbf_plugin_safe_relpath "$script"; then
        mbf::log::error "mbf plugin run: unsafe package or script path ('${pkg}', '${script}')"
        return 1
    fi

    local data_dir target_script
    data_dir="$(_mbf_plugin_data_dir)"
    target_script="${data_dir}/repos/${pkg}/${script}"
    if [ ! -f "$target_script" ]; then
        mbf::log::error "Script '${script}' not found in installed package '${pkg}' (${target_script})"
        return 1
    fi
    bash "$target_script" "$@"
}
