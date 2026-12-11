#!/usr/bin/env bats
# End-to-end tests of the real fiero-hotspot.sh against create_ap/iw doubles.

load helpers

setup_file() {
    require_container
    install_mocks
}

setup() {
    reset_state
    write_config
}

teardown() {
    if [ -s "$M/main.pid" ] && kill -0 "$(cat "$M/main.pid" 2>/dev/null)" 2>/dev/null; then
        stop_daemon >/dev/null 2>&1 || true
    fi
    kill_doubles
}

@test "start brings the AP up and records our own instance" {
    start_daemon
    pid=$(cat /run/fiero-hotspot/create_ap.pid)
    tr '\0' ' ' <"/proc/$pid/cmdline" | grep -q create_ap
    [ "$(cat /run/fiero-hotspot/ap_iface)" = ap0 ]
    [[ "$(cat /run/fiero-hotspot/confdir)" == /tmp/create_ap.wlan0.conf.* ]]
}

@test "status and clients report the running hotspot" {
    start_daemon
    run bash "$FH" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"AP iface   : ap0"* ]]
    [[ "$output" == *"Clients    : 1"* ]]

    run bash "$FH" clients
    [ "$status" -eq 0 ]
    [[ "$output" == *"aa:bb:cc:dd:ee:ff -45 dBm    192.168.12.10   phone"* ]]
}

@test "stop waits for create_ap's own cleanup and leaves nothing behind" {
    echo 3 >"$M/stop-delay"
    start_daemon
    t0=$(date +%s)
    stop_daemon
    [ $(($(date +%s) - t0)) -ge 3 ]
    grep -q clean-exit "$M/events"
    grep -q "stopped on request" "$M/start.log"
    refute grep -q unexpectedly "$M/start.log"
    refute sh -c 'ls -d /tmp/create_ap.* 2>/dev/null'
    refute pgrep -f "^hostapd"
    [ ! -e /run/fiero-hotspot/create_ap.pid ]
}

@test "passphrase never appears on a command line" {
    start_daemon
    refute grep -q "s3cret-pass" "$M/argv"
    grep -q "^--config /run/fiero-hotspot/create_ap.conf" "$M/argv"
    grep -qx "PASSPHRASE=s3cret-pass" "$M/last-config"
    grep -qx "CHANNEL=6" "$M/last-config"
    [ "$(cat "$M/conf-mode")" = 600 ]
    [ ! -e /run/fiero-hotspot/create_ap.conf ]
    refute sh -c 'ps -eo args | grep -v grep | grep -q "s3cret-pass"'
}

@test "a passphrase create_ap's config parser would mangle falls back to argv with a warning" {
    write_config
    sed -i "s/^PASSWORD=.*/PASSWORD='back\\\\slash-pass'/" /etc/fiero-hotspot.conf
    start_daemon
    grep -q "Passing them on the command line" "$M/start.log"
    grep -qF 'back\slash-pass' "$M/argv"
}

@test "another tool's create_ap on the interface is left alone" {
    bash -c "exec -a 'create_ap wlan0 wlan0 Other pass' sleep 1000" 3>&- &
    foreign=$!
    run bash "$FH" start
    [ "$status" -eq 0 ]
    [[ "$output" == *"Not touching it"* ]]
    kill -0 "$foreign"
    kill "$foreign"
}

@test "--no-virt fallback (AP on the physical card) is detected and never deleted" {
    touch "$M/no-virt"
    start_daemon
    [ "$(cat /run/fiero-hotspot/ap_iface)" = wlan0 ]
    stop_daemon
    refute grep -q "del" "$M/events"
}

@test "AP follows the upstream to a new channel" {
    start_daemon
    first=$(cat /run/fiero-hotspot/create_ap.pid)
    echo 11 >"$M/channel"
    wait_for_log "restarted on channel 11" "$M/start.log" 15
    grep -q "clean-exit $first" "$M/events"
    [ "$(cat /run/fiero-hotspot/create_ap.pid)" != "$first" ]
}

@test "hung create_ap is forced down; only its own hostapd is killed" {
    export AP_STOP_TIMEOUT=1
    touch "$M/ignore-usr1"
    bash -c "exec -a 'hostapd /tmp/other/hostapd.conf' sleep 1000" 3>&- &
    other=$!
    start_daemon
    stop_daemon
    grep -q "forcing it" "$M/stop.log"
    refute pgrep -f "hostapd /tmp/create_ap"
    kill -0 "$other"
    kill "$other"
}

@test "a failing 'iw dev link' means the interface is gone, not a roam" {
    export DEVICE_CONFIRM=1
    start_daemon
    touch "$M/link-fails"
    wait_for_log "is unusable" "$M/start.log" 25
    refute grep -q "disconnected permanently" "$M/start.log"
}

@test "a transient upstream drop is survived without restarting create_ap" {
    # Compress the grace/backoff windows so the P3 retry state machine is
    # exercised in seconds instead of the 85s worst case the defaults imply.
    export UPSTREAM_GRACE=3 UPSTREAM_BACKOFF=3 UPSTREAM_RETRIES=3
    start_daemon
    first=$(cat /run/fiero-hotspot/create_ap.pid)
    touch "$M/down"
    wait_for_log "retry window 1/3" "$M/start.log" 15
    rm -f "$M/down"
    sleep 3
    refute grep -q "disconnected permanently" "$M/start.log"
    # The whole point: the AP was never torn down and restarted underneath us.
    [ "$(cat /run/fiero-hotspot/create_ap.pid)" = "$first" ]
}

@test "a permanent upstream drop is torn down only after the retry budget" {
    export UPSTREAM_GRACE=3 UPSTREAM_BACKOFF=3 UPSTREAM_RETRIES=2 UPSTREAM_SCAN_WAIT=2
    start_daemon
    touch "$M/down"
    wait_for_log "disconnected permanently" "$M/start.log" 30
    grep -q "retry window 1/2" "$M/start.log"
    grep -q "retry window 2/2" "$M/start.log"
    grep -q 'STATE="DISCONNECTED"' /run/fiero-hotspot/state
}

@test "a forced teardown restores the pre-launch iptables baseline" {
    export AP_STOP_TIMEOUT=1
    touch "$M/ignore-usr1"
    start_daemon
    [ -f /run/fiero-hotspot/snapshot/iptables.rules ]
    stop_daemon
    wait_for_log "iptables-restore" "$M/events" 10
    # The restore must have consumed our snapshot, not something else.
    head -n1 "$M/iptables-restore.input" | grep -q '^# Generated by'
    [ ! -d /run/fiero-hotspot/snapshot ]
}

@test "a clean teardown leaves iptables alone for create_ap to restore" {
    start_daemon
    [ -f /run/fiero-hotspot/snapshot/iptables.rules ]
    stop_daemon
    refute grep -q "iptables-restore" "$M/events"
    [ ! -d /run/fiero-hotspot/snapshot ]
}

@test "unsupported upstream channel aborts without starting create_ap" {
    echo 36 >"$M/channel"
    run bash "$FH" start
    [ "$status" -eq 0 ]
    [[ "$output" == *"Channel 36 is not supported"* ]]
    [ ! -s "$M/argv" ]
}

@test "help and version need no root, config or create_ap" {
    rm -f /etc/fiero-hotspot.conf
    run su nobody -s /bin/bash -c "bash $FH version"
    [ "$status" -eq 0 ]
    [[ "$output" == "fiero-hotspot v"* ]]
    run su nobody -s /bin/bash -c "bash $FH help"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage: fiero-hotspot"* ]]
}

@test "root-only commands explain themselves to normal users" {
    for cmd in start stop restart status clients mode doctor; do
        run su nobody -s /bin/bash -c "bash $FH $cmd"
        [ "$status" -eq 1 ]
        [[ "$output" == *"requires root"* ]]
    done
}

@test "channel drift preserves the pre-launch snapshot across forced teardown" {
    export AP_STOP_TIMEOUT=1
    start_daemon
    [ -f /run/fiero-hotspot/snapshot/iptables.rules ]
    touch "$M/ignore-usr1"
    echo 11 >"$M/channel"
    wait_for_log "restarted on channel 11" "$M/start.log" 15
    [ -f /run/fiero-hotspot/snapshot/iptables.rules ]
    stop_daemon
    wait_for_log "iptables-restore" "$M/events" 10
    head -n1 "$M/iptables-restore.input" | grep -q '^# Generated by'
    [ ! -d /run/fiero-hotspot/snapshot ]
}

@test "drift to an unsupported channel exits cleanly without double-restoring" {
    start_daemon
    echo 3 >"$M/channel"
    wait_for_log "restarted on channel 3" "$M/start.log" 15
    echo 36 >"$M/channel"
    wait_for_log "is unsupported for AP broadcast" "$M/start.log" 15
    wait_daemon_exit
    refute grep -q "iptables-restore" "$M/events"
    [ ! -d /run/fiero-hotspot/snapshot ]
}

@test "restore_nm_conf anchors interface names and matches virtual ap0" {
    export AP_STOP_TIMEOUT=1
    mkdir -p /etc/NetworkManager
    printf '[keyfile]\nunmanaged-devices=interface-name:wlan01\n' >/etc/NetworkManager/NetworkManager.conf
    touch "$M/ignore-usr1"
    start_daemon
    # Should NOT clobber unrelated wlan01 entry when neither wlan0 nor ap0 is unmanaged
    printf '[keyfile]\nunmanaged-devices=interface-name:wlan01\n' >/etc/NetworkManager/NetworkManager.conf
    stop_daemon
    grep -q 'interface-name:wlan01' /etc/NetworkManager/NetworkManager.conf

    # Should restore when create_ap added virtual ap0 (even without wlan0 in NM conf)
    reset_state
    write_config
    printf '[main]\nplugins=ifupdown\n' >/etc/NetworkManager/NetworkManager.conf
    touch "$M/ignore-usr1"
    start_daemon
    printf '[main]\nplugins=ifupdown\n[keyfile]\nunmanaged-devices=interface-name:ap0\n' >/etc/NetworkManager/NetworkManager.conf
    stop_daemon
    refute grep -q 'interface-name:ap0' /etc/NetworkManager/NetworkManager.conf
    rm -rf /etc/NetworkManager
}

@test "channel drift flap rate limiter bounds runaway restarts" {
    export DRIFT_MAX_RETRIES=2 DRIFT_WINDOW=60
    start_daemon
    echo 2 >"$M/channel"
    wait_for_log "restarted on channel 2" "$M/start.log" 15
    echo 3 >"$M/channel"
    wait_for_log "restarted on channel 3" "$M/start.log" 15
    echo 4 >"$M/channel"
    wait_for_log "channel flapped" "$M/start.log" 15
    grep -q 'STATE="ERROR"' /run/fiero-hotspot/state
}

@test "mode updates AUTO_PROMPT atomically with 640 permissions" {
    run bash "$FH" mode manual
    [ "$status" -eq 0 ]
    grep -qx "AUTO_PROMPT='false'" /etc/fiero-hotspot.conf
    [ "$(stat -c '%a' /etc/fiero-hotspot.conf)" = "640" ]

    run bash "$FH" mode on
    [ "$status" -eq 0 ]
    grep -qx "AUTO_PROMPT='true'" /etc/fiero-hotspot.conf
    [ "$(stat -c '%a' /etc/fiero-hotspot.conf)" = "640" ]

    run bash "$FH" mode bogus
    [ "$status" -eq 1 ]
}

@test "clients handles blank lease lines and uppercase MAC addresses" {
    start_daemon
    confdir=$(cat /run/fiero-hotspot/confdir)
    printf '\n0 AA:BB:CC:DD:EE:FF 192.168.12.42 UpperPhone *\n   \n' >"$confdir/dnsmasq.leases"
    run bash "$FH" clients
    [ "$status" -eq 0 ]
    [[ "$output" == *"aa:bb:cc:dd:ee:ff -45 dBm    192.168.12.42   UpperPhone"* ]]
}

@test "stop during DEVICE_CONFIRM sleep does not get overwritten by DISCONNECTED" {
    export DEVICE_CONFIRM=1
    start_daemon
    touch "$M/link-fails"
    wait_for_log "Re-checking in" "$M/start.log" 10
    stop_daemon
    grep -q 'STATE="STOPPED"' /run/fiero-hotspot/state
    refute grep -q "is unusable" "$M/start.log"
}

@test "foreign create_ap launched via --config on same interface is left alone" {
    fdir=$(mktemp -d /tmp/create_ap.wlan0.conf.XXXXXXXX)
    bash -c "exec -a 'create_ap --config /tmp/foreign.conf' sleep 1000" 3>&- &
    fpid=$!
    echo "$fpid" >"$fdir/pid"
    run bash "$FH" start
    [ "$status" -eq 0 ]
    [[ "$output" == *"Not touching it"* ]]
    kill -0 "$fpid"
    kill "$fpid"
    rm -rf "$fdir"
}

@test "doctor validates hardware concurrency and system integration" {
    run bash "$FH" doctor
    [ "$status" -eq 0 ]
    [[ "$output" == *"simultaneous managed + AP mode"* ]]

    touch "$M/no-concur"
    run bash "$FH" doctor
    [ "$status" -eq 1 ]
    [[ "$output" == *"simultaneous managed + AP support"* ]]
}

@test "off-channel drift recovers after freeing the radio during scan wait" {
    export UPSTREAM_GRACE=2 UPSTREAM_BACKOFF=1 UPSTREAM_RETRIES=1 UPSTREAM_SCAN_WAIT=8
    start_daemon
    first=$(cat /run/fiero-hotspot/create_ap.pid)
    touch "$M/down"
    wait_for_log "temporarily stopping AP" "$M/start.log" 15
    wait_for_log "clean-exit $first" "$M/events" 10
    echo 11 >"$M/channel"
    rm -f "$M/down"
    wait_for_log "restarted on channel 11" "$M/start.log" 15
    grep -q "nmcli device wifi rescan ifname wlan0" "$M/events"
    [ "$(cat /run/fiero-hotspot/create_ap.pid)" != "$first" ]
    [ -f /run/fiero-hotspot/snapshot/iptables.rules ]
    grep -q 'STATE="LIVE"' /run/fiero-hotspot/state
}
