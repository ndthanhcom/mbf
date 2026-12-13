#!/usr/bin/env bash
# @mbf-module: config
# mbf:requires log
# ==============================================================================
# mbf core library: config
# Safe key-value, directive, line and block-based config file editing + backup
#
# Implementation Notes:
#   - All matching is LITERAL (no regex): keys, patterns and replacement text are
#     handed to `awk` through environment variables (`ENVIRON[...]`), so `/`, `&`,
#     `|`, `.`, `*`, `\` and quotes never need escaping and behave identically on
#     GNU awk, mawk, BusyBox and macOS BSD awk.
#   - Files are rewritten through `_mbf_replace_file` (framework.sh), which keeps
#     the original mode/owner (e.g. a 600 secrets file stays 600) and follows symlinks.
#   - Commented lines (`# ...`, `; ...`) are never treated as `key = value` entries.
# ==============================================================================

# Read config value by key from a `key = value` or `key=value` file (last match wins).
# Returns 1 when the file or key does not exist.
# Usage: mbf::config::get <file> <key>
function mbf::config::get() {
    local file="$1"
    local key="$2"
    [ -f "$file" ] || return 1
    MBF_K="$key" awk '
        BEGIN { k = ENVIRON["MBF_K"] }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            # Exact key match: the key must be followed by optional spaces and `=`
            if (index(line, k) == 1) {
                rest = substr(line, length(k) + 1)
                if (rest ~ /^[ \t]*=/) {
                    sub(/^[ \t]*=[ \t]*/, "", rest)
                    val = rest
                    found = 1
                }
            }
        }
        END { if (found) print val; exit(found ? 0 : 1) }
    ' "$file"
}

# Internal helper: apply new file content from stdin via `_mbf_replace_file`,
# or emit a unified `diff -u` preview to stderr when `MBF_DRYRUN=1`.
function _mbf_config_apply() {
    local file="$1"
    if mbf::is_dryrun; then
        local new_content diff_out=""
        new_content="$(cat; printf 'x')"
        new_content="${new_content%x}"
        if command -v diff >/dev/null 2>&1; then
            if [ -f "$file" ]; then
                diff_out="$(printf '%s' "$new_content" | diff -u "$file" - 2>/dev/null || true)"
            else
                diff_out="$(printf '%s' "$new_content" | diff -u /dev/null - 2>/dev/null || true)"
            fi
            if [ -n "$diff_out" ]; then
                mbf::is_dryrun "Diff for ${file}:"
                printf '%s\n' "$diff_out" >&2
            fi
        else
            mbf::is_dryrun "Would update ${file}"
        fi
        return 0
    fi
    _mbf_replace_file "$file"
}

# Modify or set key's value in a `key = value` or `key=value` config file (appends key if missing).
# Preserves the existing spacing around `=` (e.g. `KEY=old` stays `KEY=new`; `KEY = old` stays `KEY = new`).
# Only lines whose key is exactly `<key>` change: `port` never touches `export_port`.
# Usage: mbf::config::set <file> <key> <new_value>
function mbf::config::set() {
    local file="$1"
    local key="$2"
    local val="$3"
    [ -f "$file" ] || return 1

    MBF_K="$key" MBF_V="$val" awk '
        BEGIN { k = ENVIRON["MBF_K"]; v = ENVIRON["MBF_V"] }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (index(line, k) == 1 && substr(line, length(k) + 1) ~ /^[ \t]*=/) {
                eq_pos = index($0, "=")
                before = substr($0, 1, eq_pos)
                after  = substr($0, eq_pos + 1)
                match(after, /^[ \t]*/)
                sep = substr(after, 1, RLENGTH)
                print before sep v
                found = 1
                next
            }
            print
        }
        END { if (!found) print k " = " v }
    ' "$file" | _mbf_config_apply "$file"
}

# Read a space-separated directive (sshd_config, nginx, php-fpm style: `Key value`).
# Key match is case-insensitive and the FIRST occurrence wins (sshd semantics).
# Returns 1 when the directive is absent.
# Usage: mbf::config::get_directive /etc/ssh/sshd_config PermitRootLogin
function mbf::config::get_directive() {
    local file="$1"
    local key="$2"
    [ -f "$file" ] || return 1
    MBF_K="$key" awk '
        BEGIN { k = tolower(ENVIRON["MBF_K"]) }
        $1 ~ /^#/ { next }
        tolower($1) == k && NF >= 2 {
            v = $0
            sub(/^[ \t]*[^ \t]+[ \t]+/, "", v)
            sub(/[ \t;]+$/, "", v)
            print v
            found = 1
            exit
        }
        END { exit(found ? 0 : 1) }
    ' "$file"
}

# Idempotently set a space-separated directive (sshd_config, nginx style: `Key value`).
# Updates the FIRST active (non-commented) match case-insensitively, preserving leading
# indentation and any trailing semicolon (`;`). Appends `<key> <value>` if absent.
# Usage: mbf::config::set_directive /etc/ssh/sshd_config PermitRootLogin no
function mbf::config::set_directive() {
    local file="$1"
    local key="$2"
    local val="$3"
    [ -f "$file" ] || return 1

    MBF_K="$key" MBF_V="$val" awk '
        BEGIN { k = ENVIRON["MBF_K"]; kl = tolower(k); v = ENVIRON["MBF_V"] }
        {
            if (!found && $1 !~ /^#/ && NF >= 2 && tolower($1) == kl) {
                match($0, /^[ \t]*/)
                indent = substr($0, 1, RLENGTH)
                semi = ($0 ~ /;[ \t]*$/) ? ";" : ""
                print indent $1 " " v semi
                found = 1
                next
            }
            print
        }
        END { if (!found) print k " " v }
    ' "$file" | _mbf_config_apply "$file"
}

# Read a key inside a specific `[section]` of an INI file (`php.ini`, `my.cnf`, `systemd`).
# Last match inside `<section>` wins. Returns 1 when file, section, or key is absent.
# Usage: mbf::config::ini_get /etc/my.cnf mysqld max_connections
function mbf::config::ini_get() {
    local file="$1"
    local section="$2"
    local key="$3"
    [ -f "$file" ] || return 1

    MBF_SEC="$section" MBF_K="$key" awk '
        BEGIN { sec = ENVIRON["MBF_SEC"]; k = ENVIRON["MBF_K"]; in_sec = 0; found = 0 }
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/^[ \t]+/, "", line)
            if (line ~ /^\[[^]]+\][ \t]*$/) {
                cur = line
                sub(/^\[/, "", cur)
                sub(/\][ \t]*$/, "", cur)
                in_sec = (cur == sec) ? 1 : 0
                next
            }
            if (!in_sec || line ~ /^[#;]/ || line == "") next
            if (index(line, k) == 1) {
                rest = substr(line, length(k) + 1)
                if (rest ~ /^[ \t]*=/) {
                    sub(/^[ \t]*=[ \t]*/, "", rest)
                    sub(/[ \t]+$/, "", rest)
                    val = rest
                    found = 1
                }
            }
        }
        END { if (found) print val; exit(found ? 0 : 1) }
    ' "$file"
}

# Idempotently set `<key>` inside `[<section>]` of an INI file (`php.ini`, `my.cnf`, `systemd`).
# Preserves existing `=` spacing; inserts missing keys at the end of `[<section>]`, or
# appends a new `[<section>]` block if the section does not yet exist.
# Usage: mbf::config::ini_set /etc/my.cnf mysqld max_connections 256
function mbf::config::ini_set() {
    local file="$1"
    local section="$2"
    local key="$3"
    local val="$4"
    [ -f "$file" ] || return 1

    MBF_SEC="$section" MBF_K="$key" MBF_V="$val" awk '
        BEGIN { sec = ENVIRON["MBF_SEC"]; k = ENVIRON["MBF_K"]; v = ENVIRON["MBF_V"]; in_sec = 0; sec_seen = 0; key_done = 0 }
        {
            line = $0
            sub(/\r$/, "", line)
            trimmed = line
            sub(/^[ \t]+/, "", trimmed)
            if (trimmed ~ /^\[[^]]+\][ \t]*$/) {
                if (in_sec && !key_done) {
                    print k " = " v
                    key_done = 1
                }
                cur = trimmed
                sub(/^\[/, "", cur)
                sub(/\][ \t]*$/, "", cur)
                if (cur == sec) {
                    in_sec = 1
                    sec_seen = 1
                } else {
                    in_sec = 0
                }
                print line
                next
            }
            if (in_sec && !key_done && trimmed !~ /^[#;]/ && index(trimmed, k) == 1 && substr(trimmed, length(k) + 1) ~ /^[ \t]*=/) {
                eq_pos = index(line, "=")
                before = substr(line, 1, eq_pos)
                after  = substr(line, eq_pos + 1)
                match(after, /^[ \t]*/)
                sep = substr(after, 1, RLENGTH)
                print before sep v
                key_done = 1
                next
            }
            print line
        }
        END {
            if (!sec_seen) {
                print "[" sec "]"
                print k " = " v
            } else if (!key_done) {
                print k " = " v
            }
        }
    ' "$file" | _mbf_config_apply "$file"
}

# Append a line to the end of a config file
# Usage: mbf::config::insert <file> <line>
function mbf::config::insert() {
    local file="$1"
    shift
    [ -f "$file" ] || return 1
    mbf::is_dryrun && return 0
    printf '%s\n' "$*" >> "$file"
}

# Idempotently ensure an exact line exists in a config file (creates file if missing)
# Usage: mbf::config::ensure <file> <line>
function mbf::config::ensure() {
    local file="$1"
    shift
    local line="$*"
    if [ -f "$file" ] && grep -Fqx -- "$line" "$file" 2>/dev/null; then
        return 0
    fi
    if mbf::is_dryrun; then
        {
            [ -f "$file" ] && cat "$file"
            printf '%s\n' "$line"
        } | _mbf_config_apply "$file"
        return 0
    fi
    [ -f "$file" ] || touch "$file"
    mbf::config::insert "$file" "$line"
}

# Idempotently manage a named multi-line block in a config file:
#   # BEGIN MBF:<block_id>
#   <content>
#   # END MBF:<block_id>
# An existing block is replaced IN PLACE (its position in the file is kept).
# A new block is appended, or prepended when the 4th argument is `top`.
# Usage: mbf::config::ensure_block <file> <block_id> <content> [top]
function mbf::config::ensure_block() {
    local file="$1"
    local block_id="$2"
    local content="$3"
    local position="${4:-bottom}"
    local start_mark="# BEGIN MBF:${block_id}"
    local end_mark="# END MBF:${block_id}"

    if [ -f "$file" ] && grep -Fqx -- "$start_mark" "$file" && ! grep -Fqx -- "$end_mark" "$file"; then
        mbf::log::error "mbf::config::ensure_block: '$start_mark' has no matching '$end_mark' in $file"
        return 1
    fi

    local src_file="$file"
    if [ ! -f "$file" ]; then
        if mbf::is_dryrun; then
            src_file="/dev/null"
        else
            touch "$file"
        fi
    fi

    MBF_S="$start_mark" MBF_E="$end_mark" MBF_C="$content" MBF_POS="$position" awk '
        BEGIN {
            s = ENVIRON["MBF_S"]; e = ENVIRON["MBF_E"]; c = ENVIRON["MBF_C"]
            if (ENVIRON["MBF_POS"] == "top") { print s; print c; print e; done = 1 }
        }
        $0 == s { if (!done) { print s; print c; print e; done = 1 } skip = 1; next }
        skip && $0 == e { skip = 0; next }
        skip { next }
        { print }
        END { if (!done) { print s; print c; print e } }
    ' "$src_file" | _mbf_config_apply "$file"
}

# Delete every line containing the literal text <pattern>
# Usage: mbf::config::delete_line <file> <pattern>
function mbf::config::delete_line() {
    local file="$1"
    local match="$2"
    [ -f "$file" ] || return 1
    [ -n "$match" ] || return 1

    MBF_P="$match" awk 'index($0, ENVIRON["MBF_P"]) == 0' "$file" | _mbf_config_apply "$file"
}

# Replace every line containing the literal text <pattern> with <new_line>
# Usage: mbf::config::replace_line <file> <pattern> <new_line>
function mbf::config::replace_line() {
    local file="$1"
    local match="$2"
    shift 2
    [ -f "$file" ] || return 1
    [ -n "$match" ] || return 1

    MBF_P="$match" MBF_R="$*" awk '
        index($0, ENVIRON["MBF_P"]) > 0 { print ENVIRON["MBF_R"]; next }
        { print }
    ' "$file" | _mbf_config_apply "$file"
}

# Replace all occurrences of a literal substring in a file
# Usage: mbf::config::replace_text <file> <search> <replacement>
function mbf::config::replace_text() {
    local file="$1"
    local match="$2"
    shift 2
    [ -f "$file" ] || return 1
    [ -n "$match" ] || return 1

    MBF_P="$match" MBF_R="$*" awk '
        BEGIN { p = ENVIRON["MBF_P"]; r = ENVIRON["MBF_R"] }
        {
            out = ""
            line = $0
            while ((i = index(line, p)) > 0) {
                out = out substr(line, 1, i - 1) r
                line = substr(line, i + length(p))
            }
            print out line
        }
    ' "$file" | _mbf_config_apply "$file"
}

# Print line number of the first occurrence of fixed text in a file; returns 1 if not found
# Usage: mbf::config::line_number <file> <pattern>
function mbf::config::line_number() {
    local file="$1"
    shift
    [ -f "$file" ] || return 1

    local ln
    ln="$(grep -m1 -n -F -- "$*" "$file" 2>/dev/null | cut -d: -f1 || true)"
    if [ -n "$ln" ]; then
        printf '%s\n' "$ln"
        return 0
    fi
    return 1
}

# Insert a line immediately after the given line number (portable: no GNU `sed a`)
# Usage: mbf::config::append_after_line <file> <line_number> <text>
function mbf::config::append_after_line() {
    local file="$1"
    local ln="$2"
    shift 2
    [ -f "$file" ] || return 1

    MBF_N="$ln" MBF_T="$*" awk '
        { print }
        NR == ENVIRON["MBF_N"] + 0 { print ENVIRON["MBF_T"] }
    ' "$file" | _mbf_config_apply "$file"
}

# Create a `.mbf.bak` backup of a config file before editing (keeps mode/owner)
# Usage: mbf::config::backup /etc/ssh/sshd_config
function mbf::config::backup() {
    local file="$1"
    [ -f "$file" ] || return 1
    mbf::is_dryrun "Would back up ${file} -> ${file}.mbf.bak" && return 0
    cp -p "$file" "${file}.mbf.bak"
}

# Restore a config file from its `.mbf.bak` backup
# Usage: mbf::config::rollback /etc/ssh/sshd_config
function mbf::config::rollback() {
    local file="$1"
    if [ ! -f "${file}.mbf.bak" ]; then
        mbf::log::error "mbf::config::rollback: no backup found for $file"
        return 1
    fi
    mbf::is_dryrun "Would roll back ${file} from ${file}.mbf.bak" && return 0
    mv -f "${file}.mbf.bak" "$file"
    mbf::log::warn "Rolled back $file from backup"
}

# Safely load KEY=VALUE pairs from a `.env` file WITHOUT `source` or `eval` (zero code execution).
# Existing environment variables are preserved unless `override` is set to `1`.
# Usage: mbf::config::load_env <env_file> [override:0|1]
function mbf::config::load_env() {
    local file="${1:-}"
    local override="${2:-0}"
    if [ -z "$file" ] || [ ! -r "$file" ]; then
        mbf::log::error "mbf::config::load_env: file not readable: '${file:-}'"
        return 1
    fi

    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        # Strip leading whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue
        [[ "$line" == export[[:space:]]* ]] && line="${line#export}"
        line="${line#"${line%%[![:space:]]*}"}"
        [[ "$line" == *"="* ]] || continue

        key="${line%%=*}"
        val="${line#*=}"
        # Trim trailing whitespace on key
        key="${key%"${key##*[![:space:]]}"}"
        [[ "$key" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || continue

        # Strip surrounding matching single or double quotes
        if [[ "$val" == \"*\" ]] && [ "${#val}" -ge 2 ]; then
            val="${val:1:${#val}-2}"
        elif [[ "$val" == \'*\' ]] && [ "${#val}" -ge 2 ]; then
            val="${val:1:${#val}-2}"
        else
            # Strip unquoted inline comments (whitespace followed by #) and trailing whitespace
            val="${val%%[[:space:]]#*}"
            val="${val%"${val##*[![:space:]]}"}"
        fi

        if [ "$override" == "1" ] || [ -z "${!key+x}" ]; then
            printf -v "$key" '%s' "$val"
            # shellcheck disable=SC2163
            export "$key"
        fi
    done < "$file"
    return 0
}

# Read a secret into `<VAR_NAME>` supporting Docker/Kubernetes `<VAR_NAME>_FILE` convention
# and automatically register its value with `mbf::log::redact` so it never leaks into logs.
# Resolution order: 1) `${<VAR_NAME>_FILE}` if set, 2) `[fallback_file]`, 3) existing `${!<VAR_NAME>}`.
# Usage: mbf::config::read_secret DB_PASSWORD [/run/secrets/db_password]
function mbf::config::read_secret() {
    local var_name="${1:-}"
    local fallback_file="${2:-}"
    if [[ ! "$var_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        mbf::log::error "mbf::config::read_secret: invalid variable name '${var_name:-}'"
        return 1
    fi

    local file_var="${var_name}_FILE"
    local secret_file="${!file_var:-$fallback_file}"
    local val=""

    if [ -n "$secret_file" ]; then
        if [ ! -r "$secret_file" ]; then
            mbf::log::error "mbf::config::read_secret: secret file not readable: $secret_file"
            return 1
        fi
        val="$(cat "$secret_file")"
        val="${val%$'\r'}"
        val="${val%$'\n'}"
        printf -v "$var_name" '%s' "$val"
        # shellcheck disable=SC2163
        export "$var_name"
    else
        val="${!var_name:-}"
        if [ -z "$val" ]; then
            mbf::log::error "mbf::config::read_secret: secret '$var_name' is not set (checked ${file_var} and environment)"
            return 1
        fi
    fi

    if declare -F mbf::log::redact >/dev/null 2>&1; then
        mbf::log::redact "$val"
    fi
    return 0
}
