#!/usr/bin/env bash
# Entry point inside the test container (see tests/docker/run.sh).
set -uo pipefail

if [ "${FIERO_TEST_CONTAINER:-}" != "1" ]; then
    echo "Refusing to run outside the test container. Use tests/docker/run.sh." >&2
    exit 1
fi

cd /src || exit 1
rc=0

if [ "$#" -eq 0 ]; then
    echo "=== ShellCheck ==="
    if shellcheck -x ./fiero-hotspot.sh ./fiero-prompt.sh ./install.sh ./uninstall.sh ./tests/audit.sh ./tests/live/test_harness.sh ./lib/*.sh ./tests/docker/*.sh ./tests/docker/mocks/* &&
        shellcheck -s bash -x ./tests/docker/helpers.bash; then
        echo "clean"
    else
        rc=1
    fi

    echo
    echo "=== systemd-analyze security (must stay at or below 5.0; --threshold is x10) ==="
    systemd-analyze --offline=true security fiero-hotspot.service 2>/dev/null | grep "Overall exposure level"
    if ! systemd-analyze --offline=true --threshold=50 security fiero-hotspot.service >/dev/null 2>&1; then
        echo "FAIL: exposure score went above 5.0"
        rc=1
    fi

    suites=(tests/docker/daemon.bats tests/docker/prompt.bats tests/docker/install.bats)
else
    suites=()
    for name in "$@"; do suites+=("tests/docker/$name.bats"); done
fi

echo
echo "=== bats ==="
# A regression that makes the daemon hang must fail fast, not block CI.
export BATS_TEST_TIMEOUT="${BATS_TEST_TIMEOUT:-120}"
bats --print-output-on-failure "${suites[@]}" || rc=1

exit "$rc"
