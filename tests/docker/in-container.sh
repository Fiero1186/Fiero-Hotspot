#!/usr/bin/env bash
# Entry point inside the test container (see tests/docker/run.sh).
set -uo pipefail

if [ "${FIERO_TEST_CONTAINER:-}" != "1" ]; then
    echo "Refusing to run outside the test container. Use tests/docker/run.sh." >&2
    exit 1
fi

cd /src || exit 1
rc=0

run_systemd_analyze() {
    local sa_out sa_rc=0
    sa_out=$(systemd-analyze --offline=true --threshold=50 security fiero-hotspot.service 2>/dev/null) || sa_rc=$?
    printf '%s\n' "$sa_out" | grep "Overall exposure level" || true
    if [ "$sa_rc" -ne 0 ]; then
        echo "FAIL: exposure score went above 5.0"
        return 1
    fi
    return 0
}

run_static_checks() {
    local sc_log sa_log sc_rc=0 sa_rc=0
    sc_log=$(mktemp)
    sa_log=$(mktemp)

    (
        if shellcheck -x ./fiero-hotspot.sh ./fiero-prompt.sh ./install.sh ./uninstall.sh ./tests/audit.sh ./tests/live/test_harness.sh ./lib/*.sh ./tests/docker/*.sh ./tests/docker/mocks/* &&
            shellcheck -s bash -x ./tests/docker/helpers.bash; then
            echo "clean"
        else
            exit 1
        fi
    ) >"$sc_log" 2>&1 &
    local sc_pid=$!

    (
        run_systemd_analyze
    ) >"$sa_log" 2>&1 &
    local sa_pid=$!

    wait "$sc_pid" || sc_rc=$?
    wait "$sa_pid" || sa_rc=$?

    echo "=== ShellCheck ==="
    cat "$sc_log"
    echo
    echo "=== systemd-analyze security (must stay at or below 5.0; --threshold is x10) ==="
    cat "$sa_log"
    rm -f "$sc_log" "$sa_log"

    [ "$sc_rc" -eq 0 ] && [ "$sa_rc" -eq 0 ]
}

run_static=0
suites=()
if [ "$#" -eq 0 ]; then
    run_static=1
    suites=(tests/docker/daemon.bats tests/docker/prompt.bats tests/docker/install.bats)
else
    for name in "$@"; do
        if [ "$name" = "static" ]; then
            run_static=1
        else
            suites+=("tests/docker/$name.bats")
        fi
    done
fi

if [ "$run_static" -eq 1 ]; then
    run_static_checks || rc=1
fi

if [ "${#suites[@]}" -gt 0 ]; then
    [ "$run_static" -eq 1 ] && echo
    echo "=== bats ==="
    # A regression that makes the daemon hang must fail fast, not block CI.
    export BATS_TEST_TIMEOUT="${BATS_TEST_TIMEOUT:-120}"
    bats --print-output-on-failure "${suites[@]}" || rc=1
fi

exit "$rc"
