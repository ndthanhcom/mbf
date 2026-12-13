#!/usr/bin/env bash
# @mbf-module: log
# ==============================================================================
# mbf core library: log
# Structured terminal logging, plugin diagnostics, stack traces & file sink
#
# Output contract (which stream each level writes to):
#   info, ok          -> stderr by default (`MBF_LOG_STDERR=1`), or stdout when `MBF_LOG_STDERR=0`
#   debug, debug_plugin  -> stderr
#   warn, error       -> stderr
# Because all logs go to stderr by default, `out="$(some_mbf_function)"` captures
# only real data, never log lines.
#
# Environment Variables:
#   MBF_LOG        : Set to "1" to append all logs/errors to MBF_LOG_FILE
#   MBF_LOG_FILE   : Log file path (default: $MBF_RUNTIME_DIR/mbf.log)
#   MBF_LOG_STDERR : Set to "1" (default) to write info/ok to stderr; "0" for stdout
#   MBF_DEBUG      : Set to "1" to enable debug logs and stack traces on error
#   MBF_DEBUG_PLUGIN : Set to "1" to trace custom plugin & template resolution
#   MBF_LOG_FORMAT : Output format: `text` (default) or `json` (single-line JSON object)
#   MBF_LOG_LEVEL  : Minimum severity: `debug`, `info` (default), `warn`, `error`, or `quiet`
#   MBF_LOG_CI     : Set to "1" to emit GitHub Actions `::warning::`/`::error::` annotations
#   NO_COLOR       : Set to non-empty to disable ANSI terminal colors (also auto-disabled off-TTY)
#   FORCE_COLOR    : Set to "1" to force ANSI colors even when stdout/stderr is not a TTY
#
# Messages are printed literally (`%s`): backslashes such as `C:\new` are never
# interpreted as escape sequences.
# ==============================================================================

# mbf:state_start
MBF_LOG_FILE="${MBF_LOG_FILE:-${MBF_RUNTIME_DIR:-${TMPDIR:-/tmp}/mbf-${UID:-0}}/mbf.log}"
MBF_LOG_FORMAT="${MBF_LOG_FORMAT:-text}"
MBF_LOG_LEVEL="${MBF_LOG_LEVEL:-info}"
MBF_LOG_REDACT=()
# mbf:state_end

# Register one or more secret strings to be masked as `***` in all log output
# Usage: mbf::log::redact "$API_TOKEN" "$DB_PASS"
function mbf::log::redact() {
    local secret
    for secret in "$@"; do
        [ -n "$secret" ] || continue
        MBF_LOG_REDACT+=("$secret")
    done
}

# Internal helper: replace all registered secrets with `***` (literal, Bash 5.2 safe)
function _mbf_log_mask() {
    local text="$1"
    [ "${#MBF_LOG_REDACT[@]}" -eq 0 ] && { printf '%s' "$text"; return 0; }

    local secret out prefix
    for secret in "${MBF_LOG_REDACT[@]}"; do
        [ -n "$secret" ] || continue
        out=""
        while [[ "$text" == *"$secret"* ]]; do
            prefix="${text%%"$secret"*}"
            out="${out}${prefix}***"
            text="${text#*"$secret"}"
        done
        text="${out}${text}"
    done
    printf '%s' "$text"
}

# Internal helper: minimal JSON string escaper so `log` stays zero-dependency
function _mbf_log_json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

# Internal helper: return 0 if ANSI color should be emitted on current stdout
function _mbf_log_use_color() {
    [ -n "${NO_COLOR:-}" ] && return 1
    [ "${FORCE_COLOR:-0}" == "1" ] && return 0
    [ -t 1 ]
}

function mbf::log::is_file_enabled() {
    [ "${MBF_LOG:-0}" == "1" ]
}

function mbf::log::is_debug() {
    [ "${MBF_DEBUG:-0}" == "1" ]
}

function mbf::log::is_debug_plugin() {
    [ "${MBF_DEBUG_PLUGIN:-0}" == "1" ] || [ "${MBF_DEBUG:-0}" == "1" ]
}

function _mbf_color_code() {
    case "${1:-yellow}" in
        red)    printf '\033[0;31m' ;;
        green)  printf '\033[0;32m' ;;
        yellow) printf '\033[1;33m' ;;
        blue)   printf '\033[0;34m' ;;
        purple) printf '\033[0;35m' ;;
        cyan)   printf '\033[0;36m' ;;
        white)  printf '\033[1;37m' ;;
        *)      printf '\033[1;33m' ;;
    esac
}

# ISO-8601 local timestamp, e.g. 2026-11-16T01:30:00+0700 (zero-fork Bash 4.3+ builtin)
function _mbf_log_ts() {
    local ts=""
    printf -v ts '%(%Y-%m-%dT%H:%M:%S%z)T' -1 2>/dev/null || ts="$(date +'%Y-%m-%dT%H:%M:%S%z')"
    printf '%s\n' "$ts"
}

function _mbf_log_level_rank() {
    case "${1,,}" in
        debug|plugin-debug) printf '0\n' ;;
        info|ok|dryrun)     printf '1\n' ;;
        warn|warning)       printf '2\n' ;;
        error)              printf '3\n' ;;
        quiet|silent|none)  printf '4\n' ;;
        *)                  printf '1\n' ;;
    esac
}

function _mbf_log_should_emit() {
    local level="$1"
    local min_lvl="${MBF_LOG_LEVEL:-info}"
    if [ "$level" == "DEBUG" ] || [ "$level" == "PLUGIN-DEBUG" ]; then
        [ "${min_lvl,,}" == "quiet" ] || [ "${min_lvl,,}" == "silent" ] && return 1
        return 0
    fi
    local msg_rank min_rank
    msg_rank="$(_mbf_log_level_rank "$level")"
    min_rank="$(_mbf_log_level_rank "$min_lvl")"
    [ "$msg_rank" -ge "$min_rank" ]
}

# Internal helper: append pre-masked `<ts> [<level>] <msg>` to MBF_LOG_FILE without extra forks
function _mbf_log_append_file() {
    local ts="$1" level="$2" msg="$3"
    local target="${MBF_LOG_FILE:-${MBF_RUNTIME_DIR:-${TMPDIR:-/tmp}/mbf-${UID:-0}}/mbf.log}"
    local log_dir="${target%/*}"
    [ "$log_dir" == "$target" ] && log_dir="."
    if [ ! -d "$log_dir" ]; then
        mkdir -p "$log_dir" 2>/dev/null || true
        if [ -n "${MBF_RUNTIME_DIR:-}" ] && [[ "$log_dir" == "${MBF_RUNTIME_DIR}"* ]]; then
            chmod 700 "$log_dir" 2>/dev/null || true
        fi
    fi
    printf '%s [%s] %s\n' "$ts" "$level" "$msg" >> "$target"
}

# Append a plain-text timestamped entry to MBF_LOG_FILE
function mbf::log::write_file() {
    local level="$1"
    shift
    local msg ts=""
    msg="$(_mbf_log_mask "$*")"
    printf -v ts '%(%Y-%m-%dT%H:%M:%S%z)T' -1 2>/dev/null || ts="$(date +'%Y-%m-%dT%H:%M:%S%z')"
    _mbf_log_append_file "$ts" "$level" "$msg"
}

# Single central logging sink: prints one formatted line to the *current* stdout.
# Callers decide the stream by redirecting (`>&2`).
function _mbf_log() {
    local level="$1"
    local color="$2"
    shift 2

    local raw_msg="$*"
    # Auto-upgrade legacy `mbf::log::info "[DRYRUN] ..."` into `[DRYRUN]` yellow badge
    if [ "$level" == "INFO" ] && [[ "$raw_msg" == "[DRYRUN] "* ]]; then
        level="DRYRUN"
        color="yellow"
        raw_msg="${raw_msg#"[DRYRUN] "}"
    fi

    _mbf_log_should_emit "$level" || return 0

    local msg ts=""
    msg="$(_mbf_log_mask "$raw_msg")"
    printf -v ts '%(%Y-%m-%dT%H:%M:%S%z)T' -1 2>/dev/null || ts="$(date +'%Y-%m-%dT%H:%M:%S%z')"

    if [ "${MBF_LOG_FORMAT:-text}" == "json" ]; then
        printf '{"timestamp":"%s","level":"%s","message":"%s"}\n' \
            "$(_mbf_log_json_escape "$ts")" \
            "$(_mbf_log_json_escape "$level")" \
            "$(_mbf_log_json_escape "$msg")"
    elif [ "${MBF_LOG_CI:-0}" == "1" ] && [ "$level" == "WARN" ]; then
        printf '::warning::%s\n' "$msg"
    elif [ "${MBF_LOG_CI:-0}" == "1" ] && [ "$level" == "ERROR" ]; then
        printf '::error::%s\n' "$msg"
    elif ! _mbf_log_use_color; then
        printf '%s [%s] %s\n' "$ts" "$level" "$msg"
    else
        printf '\033[0;34m%s %s[%s] %s\033[0m\n' "$ts" "$(_mbf_color_code "$color")" "$level" "$msg"
    fi

    if mbf::log::is_file_enabled; then
        _mbf_log_append_file "$ts" "$level" "$msg"
    fi
}

# Print an info/ok line to stderr by default, or to stdout when MBF_LOG_STDERR=0
function _mbf_log_out() {
    if [ "${MBF_LOG_STDERR:-1}" == "0" ]; then
        _mbf_log "$@"
    else
        _mbf_log "$@" >&2
    fi
}

function mbf::log::info() {
    _mbf_log_out "INFO" "cyan" "$*"
}

function mbf::log::ok() {
    _mbf_log_out "OK" "green" "$*"
}

function mbf::log::warn() {
    if [ "${MBF_LOG_CI:-0}" == "1" ] && [ "${MBF_LOG_FORMAT:-text}" != "json" ]; then
        _mbf_log "WARN" "yellow" "$*"
    else
        _mbf_log "WARN" "yellow" "$*" >&2
    fi
}

function mbf::log::error() {
    if [ "${MBF_LOG_CI:-0}" == "1" ] && [ "${MBF_LOG_FORMAT:-text}" != "json" ]; then
        _mbf_log "ERROR" "red" "$*"
    else
        _mbf_log "ERROR" "red" "$*" >&2
    fi
    if mbf::log::is_debug; then
        mbf::log::stack_trace >&2
    fi
}

# Debug line with caller location `(file:line:function)`
function mbf::log::debug() {
    if mbf::log::is_debug; then
        local loc
        loc="$(basename "${BASH_SOURCE[1]:-script}"):${BASH_LINENO[0]:-0}:${FUNCNAME[1]:-main}"
        _mbf_log "DEBUG" "purple" "(${loc}) $*" >&2
    fi
    return 0
}

# Dedicated logger for troubleshooting custom libraries/plugins & template resolution
function mbf::log::debug_plugin() {
    if mbf::log::is_debug_plugin; then
        local loc
        loc="$(basename "${BASH_SOURCE[1]:-framework}"):${BASH_LINENO[0]:-0}"
        _mbf_log "PLUGIN-DEBUG" "purple" "(${loc}) $*" >&2
    fi
    return 0
}

# Print current bash call stack
function mbf::log::stack_trace() {
    local i depth="${#FUNCNAME[@]}"
    printf '  Stack trace:\n'
    for ((i = 1; i < depth; i++)); do
        printf '    at %s (%s:%s)\n' "${FUNCNAME[$i]:-main}" "${BASH_SOURCE[$i]:-unknown}" "${BASH_LINENO[$((i - 1))]:-0}"
    done
}

function mbf::log::xtrace_on() {
    export PS4='+(${BASH_SOURCE##*/}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'
    set -x
}

function mbf::log::xtrace_off() {
    set +x
}

# Intentional fatal termination helper (one of the two terminal actions in mbf,
# together with `-h/--help` in `mbf::args::parse`)
function mbf::die() {
    mbf::log::error "$*"
    exit 1
}
