#!/usr/bin/env bash
set -u

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

FAILURES=0
SKIPPED=()

echo "=== 1. Shell Syntax Verification (bash -n) ==="
while IFS= read -r -d '' script; do
    if ! bash -n "$script"; then
        echo "[FAIL] Syntax error in $script"
        FAILURES=$((FAILURES + 1))
    fi
done < <(find . -type f \( -name "*.sh" -o -path "./lib/*" -o -path "./tests/docker/mocks/*" -o -name "*.bash" \) -print0)

echo -e "\n=== 2. Static Analysis (shellcheck) ==="
if command -v shellcheck >/dev/null 2>&1; then
    mapfile -d '' STRICT_SCRIPTS < <(find . -type f \( -name "*.sh" -o -path "./lib/*" -o -path "./tests/docker/mocks/*" \) ! -path "./tests/live/test_harness.sh" -print0)
    if ! shellcheck -x "${STRICT_SCRIPTS[@]}"; then
        FAILURES=$((FAILURES + 1))
    fi
    if [ -f ./tests/docker/helpers.bash ] && ! shellcheck -s bash -x ./tests/docker/helpers.bash; then
        FAILURES=$((FAILURES + 1))
    fi
    if [ -f ./tests/live/test_harness.sh ] && ! shellcheck -x ./tests/live/test_harness.sh; then
        FAILURES=$((FAILURES + 1))
    fi
else
    echo "[SKIP] shellcheck not installed."
    SKIPPED+=("shellcheck")
fi

echo -e "\n=== 3. Systemd Unit Sandboxing (systemd-analyze) ==="
while IFS= read -r -d '' unit; do
    echo "Auditing: $unit"
    score=$(systemd-analyze --offline=true security "$unit" 2>/dev/null | grep "Overall exposure level")
    echo "  -> $score"
    if [[ "$score" =~ EXPOSED ]]; then
        echo "[WARN] $unit has an EXPOSED security rating."
    fi
done < <(find . -type f -name "*.service" -print0)

echo -e "\n=== 4. Secret & Token Detection (gitleaks) ==="
if command -v gitleaks >/dev/null 2>&1; then
    gitleaks detect --no-git --verbose || FAILURES=$((FAILURES + 1))
else
    echo "[SKIP] gitleaks not installed."
    SKIPPED+=("gitleaks")
fi

echo -e "\n----------------------------------------"
if [ "$FAILURES" -ne 0 ]; then
    echo "Audit finished with $FAILURES failure(s)."
    exit 1
elif [ "${#SKIPPED[@]}" -ne 0 ]; then
    # Never report "clean" for checks that did not run.
    echo "Audit INCOMPLETE: no failures, but these checks were skipped: ${SKIPPED[*]}"
    exit 2
else
    echo "Repository audit clean. Zero defects found."
    exit 0
fi
