#!/usr/bin/env bash
# ==============================================================================
# mbf Automated Test Runner
# Runs test/unit/test_*.sh and test/plugins/test_*.sh
# Usage: [MBF_TEST_JOBS=4] bash test/run.sh [filter]
# ==============================================================================

TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MBF_HOME="$(cd "${TEST_ROOT}/.." && pwd)"
FILTER="${1:-}"
JOBS="${MBF_TEST_JOBS:-1}"

TOTAL_SUITES=0
FAILED_SUITES=0

printf '\033[1;33mmbf Automated Test Runner\033[0m\n'

SUITES=()
for test_file in "${TEST_ROOT}"/unit/test_*.sh "${TEST_ROOT}"/plugins/test_*.sh; do
    [ -f "$test_file" ] || continue
    if [ -n "$FILTER" ] && [[ "$test_file" != *"$FILTER"* ]]; then
        continue
    fi
    SUITES+=("$test_file")
done

if [ "$JOBS" -gt 1 ] && [ "${#SUITES[@]}" -gt 1 ]; then
    OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mbf.testrun.XXXXXX")"
    trap 'rm -rf "$OUT_DIR"' EXIT
    RUNNING=0
    IDX=0
    for test_file in "${SUITES[@]}"; do
        TOTAL_SUITES=$((TOTAL_SUITES + 1))
        IDX=$((IDX + 1))
        out_f="${OUT_DIR}/$(printf '%03d' "$IDX").out"
        rc_f="${OUT_DIR}/$(printf '%03d' "$IDX").rc"
        (
            rc=0
            bash "$test_file" >"$out_f" 2>&1 || rc=$?
            printf '%d\n' "$rc" >"$rc_f"
        ) &
        RUNNING=$((RUNNING + 1))
        if [ "$RUNNING" -ge "$JOBS" ]; then
            wait -n 2>/dev/null || true
            RUNNING=$((RUNNING - 1))
        fi
    done
    while [ "$RUNNING" -gt 0 ]; do
        wait -n 2>/dev/null || true
        RUNNING=$((RUNNING - 1))
    done
    for ((i = 1; i <= IDX; i++)); do
        out_f="${OUT_DIR}/$(printf '%03d' "$i").out"
        rc_f="${OUT_DIR}/$(printf '%03d' "$i").rc"
        [ -f "$out_f" ] && cat "$out_f"
        [ "$(cat "$rc_f" 2>/dev/null || echo 1)" -ne 0 ] && FAILED_SUITES=$((FAILED_SUITES + 1))
    done
else
    for test_file in "${SUITES[@]}"; do
        TOTAL_SUITES=$((TOTAL_SUITES + 1))
        if ! bash "$test_file"; then
            FAILED_SUITES=$((FAILED_SUITES + 1))
        fi
    done
fi

if command -v shellcheck >/dev/null 2>&1 && [ -z "$FILTER" ] && [ -z "${CI:-}" ]; then
    printf '\n\033[1;36m=== Running ShellCheck ===\033[0m\n'
    TOTAL_SUITES=$((TOTAL_SUITES + 1))
    sc_failed=0
    for sc_file in "${MBF_HOME}/framework.sh" "${MBF_HOME}/bin/mbf" "${MBF_HOME}/install.sh" "${MBF_HOME}"/lib/*.sh "${MBF_HOME}"/plugins/*.sh "${MBF_HOME}"/tools/*.sh; do
        [ -f "$sc_file" ] || continue
        if command -v timeout >/dev/null 2>&1; then
            timeout 20s shellcheck -S warning "$sc_file" || sc_failed=1
        else
            shellcheck -S warning "$sc_file" || sc_failed=1
        fi
    done
    if [ "$sc_failed" -eq 0 ]; then
        printf '  \033[0;32m✓\033[0m shellcheck passed\n'
    else
        FAILED_SUITES=$((FAILED_SUITES + 1))
    fi
fi

printf '\n==================================================\n'
if [ "$FAILED_SUITES" -eq 0 ]; then
    printf '\033[0;32mALL %d TEST SUITES PASSED!\033[0m\n' "$TOTAL_SUITES"
    exit 0
else
    printf '\033[0;31m%d OF %d TEST SUITES FAILED!\033[0m\n' "$FAILED_SUITES" "$TOTAL_SUITES"
    exit 1
fi
