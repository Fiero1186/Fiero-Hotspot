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
done < <(find . \( -path ./.git -o -path './test-logs-*' \) -prune -o -type f \( -name "*.sh" -o -path "./lib/*" -o -path "./tests/docker/mocks/*" -o -name "*.bash" \) -print0)

echo -e "\n=== 2. Static Analysis (shellcheck) ==="
if command -v shellcheck >/dev/null 2>&1; then
    mapfile -d '' STRICT_SCRIPTS < <(find . \( -path ./.git -o -path './test-logs-*' \) -prune -o -type f \( -name "*.sh" -o -path "./lib/*" -o -path "./tests/docker/mocks/*" \) -print0)
    if ! shellcheck -x "${STRICT_SCRIPTS[@]}"; then
        FAILURES=$((FAILURES + 1))
    fi
    if [ -f ./tests/docker/helpers.bash ] && ! shellcheck -s bash -x ./tests/docker/helpers.bash; then
        FAILURES=$((FAILURES + 1))
    fi
else
    echo "[SKIP] shellcheck not installed."
    SKIPPED+=("shellcheck")
fi

echo -e "\n=== 3. Systemd Unit Sandboxing (systemd-analyze) ==="
if command -v systemd-analyze >/dev/null 2>&1; then
    while IFS= read -r -d '' unit; do
        echo "Auditing: $unit"
        score=""
        if sa_out=$(systemd-analyze --offline=true --threshold=50 security "$unit" 2>/dev/null); then
            score=$(printf '%s\n' "$sa_out" | grep "Overall exposure level" || true)
            echo "  -> $score"
        else
            score=$(printf '%s\n' "$sa_out" | grep "Overall exposure level" || true)
            echo "  -> $score"
            echo "[FAIL] $unit failed systemd-analyze security check (5.0 threshold)."
            FAILURES=$((FAILURES + 1))
        fi
        if [[ "$score" =~ EXPOSED ]]; then
            echo "[WARN] $unit has an EXPOSED security rating."
        fi
    done < <(find . \( -path ./.git -o -path './test-logs-*' \) -prune -o -type f -name "*.service" -print0)
else
    echo "[SKIP] systemd-analyze not installed."
    SKIPPED+=("systemd-analyze")
fi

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
