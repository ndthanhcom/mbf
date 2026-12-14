#!/usr/bin/env bash
# ==============================================================================
# mbf (Micro Bash Framework) One-Command Installer
#
# Remote install (latest or pinned tag):
#   curl -fsSL https://raw.githubusercontent.com/ndthanhcom/mbf/master/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/ndthanhcom/mbf/v1.0.0/install.sh | bash -s -- --version v1.0.0
#
# Local install:
#   bash install.sh [--in-place] [--prefix ~/.mbf] [--rc-file ~/.bashrc] [--version v1.0.0]
# ==============================================================================

set -e

REPO_URL="${MBF_REPO_URL:-https://github.com/ndthanhcom/mbf.git}"
INSTALL_DIR="${MBF_INSTALL_DIR:-$HOME/.mbf}"
VERSION_REF="${MBF_VERSION_REF:-}"
IN_PLACE=0
CUSTOM_RC_FILE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --in-place)
            IN_PLACE=1
            shift 1
            ;;
        --prefix)
            [ $# -ge 2 ] || { echo "[mbf] Error: --prefix requires a directory argument" >&2; exit 1; }
            INSTALL_DIR="$2"
            shift 2
            ;;
        --rc-file)
            [ $# -ge 2 ] || { echo "[mbf] Error: --rc-file requires a file path argument" >&2; exit 1; }
            CUSTOM_RC_FILE="$2"
            shift 2
            ;;
        --version)
            [ $# -ge 2 ] || { echo "[mbf] Error: --version requires a tag argument" >&2; exit 1; }
            VERSION_REF="$2"
            shift 2
            ;;
        -*)
            echo "[mbf] Error: unknown option '$1'" >&2
            exit 1
            ;;
        *)
            shift 1
            ;;
    esac
done

check_requirements() {
    local bash_major="${MBF_BASH_MAJOR_OVERRIDE:-${BASH_VERSINFO[0]:-0}}"
    local bash_minor="${MBF_BASH_MINOR_OVERRIDE:-${BASH_VERSINFO[1]:-0}}"
    if [ "$bash_major" -lt 4 ] || { [ "$bash_major" -eq 4 ] && [ "$bash_minor" -lt 3 ]; }; then
        echo "[mbf] Error: Bash >= 4.3 is required (current: ${BASH_VERSION:-unknown}). On macOS run: brew install bash" >&2
        exit 1
    fi

    local missing="" cmd
    for cmd in git awk sed grep mktemp; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing="${missing} ${cmd}"
        fi
    done
    if [ -n "$missing" ]; then
        echo "[mbf] Error: missing required tool(s):${missing}" >&2
        echo "[mbf] Install them first (e.g. apt-get install -y${missing} | apk add${missing} | brew install${missing})" >&2
        exit 1
    fi

    local optional_missing=""
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        optional_missing="${optional_missing} curl"
    fi
    if ! command -v ssh >/dev/null 2>&1; then
        optional_missing="${optional_missing} ssh"
    fi
    if [ -n "$optional_missing" ]; then
        echo "[mbf] Note: optional tool(s) not found (needed for net/ssh/remote):${optional_missing}" >&2
    fi
}

check_requirements

SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
if [ -n "$SCRIPT_SOURCE" ] && [ -f "$(dirname "$SCRIPT_SOURCE")/framework.sh" ]; then
    LOCAL_SRC_DIR="$(cd "$(dirname "$SCRIPT_SOURCE")" && pwd)"
else
    LOCAL_SRC_DIR=""
fi

if [ "$IN_PLACE" -eq 1 ] && [ -n "$LOCAL_SRC_DIR" ]; then
    INSTALL_DIR="$LOCAL_SRC_DIR"
elif [ -n "$LOCAL_SRC_DIR" ]; then
    if [ "$LOCAL_SRC_DIR" != "$INSTALL_DIR" ]; then
        mkdir -p "$INSTALL_DIR"
        cp -R "${LOCAL_SRC_DIR}/." "$INSTALL_DIR/"
    fi
else
    if [ -d "$INSTALL_DIR/.git" ]; then
        if [ -n "$VERSION_REF" ]; then
            echo "[mbf] Checking out pinned version '$VERSION_REF' in $INSTALL_DIR..."
            git -C "$INSTALL_DIR" fetch --tags origin
            git -C "$INSTALL_DIR" checkout "$VERSION_REF"
        else
            echo "[mbf] Updating existing installation in $INSTALL_DIR..."
            git -C "$INSTALL_DIR" pull --ff-only
        fi
    else
        if [ -n "$VERSION_REF" ]; then
            echo "[mbf] Cloning mbf ($VERSION_REF) into $INSTALL_DIR..."
            git clone --depth 1 --branch "$VERSION_REF" "$REPO_URL" "$INSTALL_DIR"
        else
            echo "[mbf] Cloning mbf into $INSTALL_DIR..."
            git clone "$REPO_URL" "$INSTALL_DIR"
        fi
    fi
fi

chmod +x "$INSTALL_DIR/bin/mbf" "$INSTALL_DIR/framework.sh" 2>/dev/null || true

# Append/replace idempotent initialization block (with shell completion) in target shell profile(s)
configure_rc_file() {
    local rc_file="$1"
    local marker_start="# >>> mbf initialize >>>"
    local marker_end="# <<< mbf initialize <<<"
    local comp_line='[ -n "${BASH_VERSION:-}" ] && command -v mbf >/dev/null 2>&1 && eval "$(mbf completion bash)"'

    case "$(basename "$rc_file")" in
        *zsh*)
            comp_line='[ -n "${ZSH_VERSION:-}" ] && command -v mbf >/dev/null 2>&1 && eval "$(mbf completion zsh)"'
            ;;
    esac

    if [ ! -f "$rc_file" ]; then
        touch "$rc_file"
    fi

    # Remove any previous MBF block (CRLF-safe; only strips block when both start & end markers exist)
    local tmp_rc has_pair=0
    tmp_rc="$(mktemp "${rc_file}.mbf.tmp.XXXXXX")" || return 1
    if grep -Fq "$marker_start" "$rc_file" 2>/dev/null && grep -Fq "$marker_end" "$rc_file" 2>/dev/null; then
        has_pair=1
    fi
    awk -v start="$marker_start" -v end="$marker_end" -v has_pair="$has_pair" '
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/[[:space:]]+$/, "", line)
        }
        has_pair == 1 && line == start { skip = 1; next }
        has_pair == 1 && line == end   { skip = 0; next }
        skip          { next }
        line ~ /^export[[:space:]]+MBF_HOME=/ { next }
        line ~ /^export[[:space:]]+PATH="\$MBF_HOME\/bin:\$PATH"$/ { next }
        line ~ /mbf completion (bash|zsh)/ { next }
        { print }
    ' "$rc_file" > "$tmp_rc"
    if [ -L "$rc_file" ]; then
        cat "$tmp_rc" > "$rc_file" && rm -f "$tmp_rc"
    else
        mv -f "$tmp_rc" "$rc_file"
    fi

    cat <<EOF >> "$rc_file"
$marker_start
export MBF_HOME="$INSTALL_DIR"
export PATH="\$MBF_HOME/bin:\$PATH"
$comp_line
$marker_end
EOF
    echo "[mbf] Configured $rc_file"
}

if [ -n "$CUSTOM_RC_FILE" ]; then
    configure_rc_file "$CUSTOM_RC_FILE"
else
    configured_any=0
    if [ -f "$HOME/.bashrc" ]; then
        configure_rc_file "$HOME/.bashrc"
        configured_any=1
    fi
    if [ -f "$HOME/.bash_profile" ]; then
        configure_rc_file "$HOME/.bash_profile"
        configured_any=1
    fi
    if [ -f "$HOME/.zshrc" ]; then
        configure_rc_file "$HOME/.zshrc"
        configured_any=1
    fi
    if [ "$configured_any" -eq 0 ]; then
        configure_rc_file "$HOME/.bashrc"
    fi
fi

echo "[mbf] Installation complete! Run 'source ~/.bashrc' (or ~/.zshrc / ~/.bash_profile) or start a new shell."
