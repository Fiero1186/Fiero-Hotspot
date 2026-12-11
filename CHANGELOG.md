# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project uses
[Semantic Versioning](https://semver.org/).

## [2.4.3] - 2026-12-11

### Changed
- **Startup & teardown polling (`fiero-hotspot.sh`, `ARCHITECTURE.md`)**: Dropped upfront `sleep 0.5` in `wait_for_ap`, reused cached `$CONFDIR_FILE` with `find_confdir` fallback, cached `escape_regex "$confdir"`, switched to `0.2s` ticks (`AP_START_TIMEOUT * 5`), polled `stop_create_ap` at `0.1s` for `1s` then `0.5s`, skipped trailing sleeps on final loop iterations, and replaced `$(cat ...)` / `head -n1` reads with `IFS= read -r`.
- **Channel discovery (`lib/common.sh`)**: Collapsed `parse_supported_channels` into a single `mawk`-compatible `awk` pass (`tolower($0)`) and added `/sys/class/net/$iface/phy80211/name` fast path to `refresh_supported_channels` with `iw dev ... info` fallback.
- **Configurable test timeouts & CI/Bats speedups (`fiero-hotspot.sh`, `fiero-hotspot.conf.example`, `.github/workflows/ci.yml`, `tests/docker/*`)**: Added validated (`>= 1`) env overrides for `DEVICE_CONFIRM` and `AP_STOP_TIMEOUT` wired into slow `daemon.bats` forced-teardown and link-fail tests, replaced unconditional `reset_state()` / `start_watcher()` / cancel-test sleeps with polling, gated `daemon.bats` `teardown` `stop_daemon`, dropped `ca-certificates` from `Dockerfile`, deduplicated `systemd-analyze`, and added Buildx GHA layer caching with parallel `static`/`daemon`/`prompt`/`install` container runs.

## [2.4.2] - 2026-12-11

### Changed
- **Hot-path channel parsing (`lib/common.sh`, `fiero-hotspot.sh`, `fiero-prompt.sh`)**: Added pure-Bash `_freq_to_channel` and `_parse_channel_from_info_line` helpers, rewrote `get_channel` to scan `iw dev ... info` in Bash without `grep`/`awk`/subshells, and parsed `Connected to` + `freq:` directly from `iw dev ... link` output with `get_channel` fallback.
- **`fiero-prompt.sh` & `lib/common.sh` overhead**: Pre-checked `$watch_lock` before spawning `setsid ... watch`, deferred `detect_wifi_interfaces` to the online branch, collapsed `validate_config_permissions` to a single `stat -c '%a|%U'`, and replaced `id -u`, `date`, `dirname`, `cut`, and `cat` calls with Bash builtins (`$EUID`, `printf '%(%s)T'`, `IFS=... read -r`).
- **Installer, uninstaller, audit & harness**: Added static `PATH` to `install.sh` and `uninstall.sh`, consolidated `install.sh` power-supply probing, deferred `snapshot_deploy_targets` until after validation, atomically staged `99-fiero-hotspot.rules`, dropped spurious `udevadm trigger` on install/`--update`, gated `uninstall.sh` stop/reload calls, enforced `systemd-analyze --threshold=50` in `tests/audit.sh`, and cleaned up `tests/live/test_harness.sh` (`validate_config_permissions`, non-login `su`, retired drifted inline replicas).

### Fixed
- **Daemon steady-state `poll_int` latch (`fiero-hotspot.sh`)**: Added `STEADY_POLL=2` and reset `poll_int="$STEADY_POLL"` on both normal and post-scan link recovery so transient upstream drops no longer lock steady-state polling at `1s`.
- **Watcher FD 8 leak (`fiero-prompt.sh`)**: Closed FD 8 (`8>&-`) on `coproc TAILER` and `notify-send` inside `watch_events()`.
- **Doc sync**: Updated `ARCHITECTURE.md`, `README.md`, and `fiero-hotspot.conf.example` (`2s`/`1s` poll cadence, `read -t 30` idle checks, `EVENTS_MAX_LINES`, and `lib/common.sh` helper inventory).

## [2.4.1] - 2026-12-08

### Fixed
- **Live test harness `nobody` privilege drop**: `tests/live/test_harness.sh` Phase 9a now uses `setpriv` (falling back to `su` if unavailable) to test unprivileged `start`/`stop`/`status` rejection as `nobody`, avoiding PAM account-expiration failures (`su: User account has expired`).

## [2.4.0] - 2026-12-08

### Added
- **Bare passwordless CLI control**: `fiero-hotspot start`, `stop`, `restart`, and `status` now auto-elevate via `/usr/bin/sudo -n` when invoked bare from `/usr/local/bin/fiero-hotspot` by a user permitted in `/etc/sudoers.d/fiero-hotspot`.
- **Outdated sudoers check in `doctor`**: warns when `/etc/sudoers.d/fiero-hotspot` passes `visudo -cf` but is missing the CLI rules (`sudo ./install.sh --update`).
- **Sudoers policy tests**: added `tests/docker/install.bats` coverage using real `/usr/bin/sudo -l` and bare `status`/`clients`/`doctor`/`mode` checks, and updated `tests/live/test_harness.sh` Phase 9a.

### Changed
- **Expanded `/etc/sudoers.d/fiero-hotspot` allowlist**: `install.sh` now grants `$TARGET_USER` exact-match `NOPASSWD` access for `/usr/local/bin/fiero-hotspot {start,stop,restart,status}` alongside the existing `/usr/bin/systemctl {start,stop} fiero-hotspot.service` rules used by `fiero-prompt`. `clients`, `doctor`, `mode`, `systemctl restart|enable|disable`, `install.sh`, and `uninstall.sh` continue to require a `sudo` password.

## [2.3.0] - 2026-12-08

### Added
- **Shared library `lib/common.sh` (`/usr/local/lib/fiero-hotspot/common.sh`)**: consolidated `log`, `shquote`, `escape_regex`, `has_non_printable_ascii`, `config_safe_value`, `freq_to_channel`, `parse_channel_from_info_line`, `get_channel`, `detect_wifi_interfaces`, `parse_supported_channels`, `refresh_supported_channels`, `ac_online`, and `validate_config_permissions` across `fiero-hotspot.sh`, `fiero-prompt.sh`, `install.sh`, and `tests/live/test_harness.sh`.
- **Control lock (`/run/fiero-hotspot.ctrl.lock`, FD `7`)**: serialises `start` startup `$PID_FILE` creation, `stop`, and `cleanup` traps without blocking on the daemon lifetime lock (FD `9`).
- **Channel-drift flap rate limiter**: bounds runaway channel-drift restarts (`DRIFT_MAX_RETRIES=5` within `DRIFT_WINDOW=120` seconds by default), emitting `ERROR` and exiting `75` if exceeded.
- **New CLI subcommands `doctor` and `restart`**: `sudo fiero-hotspot doctor` performs a read-only hardware concurrency, permission, and integration audit; `sudo fiero-hotspot restart` restarts cleanly via systemd or direct teardown/relaunch.
- **Installer `--update` flag and transactional rollback**: refreshes installed scripts, shared library, systemd unit, udev rule, and sudoers drop-in non-interactively while preserving valid configs, and restores backed-up install targets if `visudo` or deployment fails.
- **Expanded `bats` test coverage**: added regression tests for snapshot preservation across channel drift, anchored `restore_nm_conf`, drift flap bounding, atomic `mode` updates, malformed/uppercase `clients` leases, `stop` during `DEVICE_CONFIRM`, `--config` foreign `create_ap` detection, `doctor`, watcher `SIGTERM` / idle bus-loss teardown, and `install.sh --update`.

### Changed
- **Fast upstream-loss detection and radio-free off-channel drift recovery (~17s total, down from 85s)**: tightened defaults to `UPSTREAM_GRACE=5`, `UPSTREAM_RETRIES=2`, `UPSTREAM_BACKOFF=2`, `UPSTREAM_RECHECK=1`, and added `UPSTREAM_SCAN_WAIT=6` so an active `ap0` no longer locks single-radio cards off-channel for 85s; after 11s `ap0` is stopped in `drift` mode to let NetworkManager scan/re-associate for up to 6s before giving up (`DISCONNECTED`, exit `75`) or relaunching on the new channel.
- **`fiero-hotspot.service` tightened to `3.3 OK`**: switched `ProtectHome=read-only` to `ProtectHome=true` and added `KeyringMode=private`.
- **Test suite reorganized**: moved `audit.sh` to `tests/audit.sh`, `test_harness.sh` to `tests/live/test_harness.sh`, and Docker/bats files (`Dockerfile`, `run.sh`, `in-container.sh`, `helpers.bash`, `*.bats`, `mocks/`) to `tests/docker/`.
- **Zero-fork uptime reads and strict ShellCheck**: `/proc/uptime` reads and `ac_online` now use pure bash builtins; global ShellCheck `-e` exclusions were removed from `tests/audit.sh` and `tests/docker/in-container.sh`.
- **`tests/live/test_harness.sh` Phases 4–7**: replaced drifted hand-copied replicas with direct sourcing of `lib/common.sh`.

### Fixed
- **Snapshot corruption on channel drift**: `stop_create_ap drift` now preserves `/run/fiero-hotspot/snapshot` and marks clean drift teardowns with `snapshot/.clean` so subsequent drift relaunches keep the true pre-daemon baseline and aborted drift paths avoid double-restoring.
- **`restore_nm_conf` substring collision & virtual AP matching**: anchored interface matching prevents `wlan0` from matching `wlan01` and checks both `$INTERFACE` and `$ap_iface` (e.g. `ap0`).
- **World-readable passphrase race in `fiero-hotspot mode`**: `update_auto_prompt` now stages updates under `umask 077`, sets `root:<target>` and `640`, and atomically `mv -f`s into `/etc/fiero-hotspot.conf` instead of running `sed -i`.
- **`clients_hotspot` blank-lease crash & case sensitivity**: skips empty MAC fields (preventing `bash: bad array subscript`) and normalizes MAC lookups to lowercase.
- **Watcher orphan `tail` & post-logout leak**: `fiero-prompt watch` now traps `EXIT`/`TERM`/`INT` to reap its `tail -n0 -F` coprocess and uses `read -t 30` to detect vanished session buses or unlinked lock files even on idle event streams.
- **Overlapping `start`/`stop` & `DEVICE_CONFIRM` races**: `$STOP_FLAG` is polled across `wait_for_ap`, `monitor_hotspot`, and after `DEVICE_CONFIRM` sleep so a requested stop is never overwritten with `ERROR` or `DISCONNECTED`.
- **`uninstall.sh` runtime cleanup**: removes `/usr/local/lib/fiero-hotspot`, `/run/fiero-hotspot.ctrl.lock`, and `/run/user/*/fiero-prompt.watch.lock`.

## [2.2.0] - 2026-09-30

### Added
- **Upstream link state is now classified before acting.** `monitor_hotspot`
  distinguishes a `gone` interface (device removed from `nl80211`) from a
  `down` one (a roam or a dropped association). A vanished device gets a single
  5s re-confirm instead of being treated as a transient disconnect, so a driver
  or hardware event is no longer confused with ordinary Wi-Fi loss.
- **Exponential backoff on upstream loss.** A dropped upstream connection is
  now held through a 15s grace window and then retried at 10s, 20s and 40s
  (3 windows) before the hotspot is torn down — roughly 85s of tolerance, up
  from tearing down on the first missed poll. A successful re-association resets
  the ladder.
- **Pre-launch system-state snapshots.** `snapshot_system_state` records
  `ip_forward`, the interface's `forwarding` flag, the full `iptables-save`
  ruleset and the NetworkManager config into a `0700` `snapshot/` directory
  before `create_ap` launches, and restores them on teardown. The snapshot is
  taken once per daemon run, not per relaunch, so a drifted system can never
  become its own rollback baseline.
- **Parent-scoped process-tree teardown.** `descendant_pids` collects the
  `create_ap` process tree breadth-first over `/proc` parent-child edges while
  the parent is still alive, then reaps it with TERM/1s/KILL. Matching PIDs
  rather than command lines means a `hostapd` from another instance, or from
  another mount namespace, can never be killed.
- **Bounded crash recovery.** The service gained `Restart=on-failure`,
  `RestartSec=10`, `RestartPreventExitStatus=75` and
  `StartLimitIntervalSec=300`/`StartLimitBurst=3`. A crashed `create_ap` is
  now retried; a dead upstream (exit 75) is not, and a persistent fault can no
  longer loop indefinitely.
- **New documentation: [ARCHITECTURE.md](ARCHITECTURE.md).** Component map, the
  seven-state state machine, the complete `/run/fiero-hotspot` file contract,
  the privilege boundary, and the drift/backoff recovery paths.

### Changed
- **PID validation hardened.** `is_create_ap_pid` now rejects zombies and
  anchors its `create_ap` command-line match on both ends (`(^|/)create_ap( |$)`),
  so PID reuse, a defunct child, and a process that merely mentions `create_ap`
  can no longer be mistaken for the AP.
- **Config validation is now a hard dependency check.** `load_config` verifies
  `iw pgrep pkill create_ap flock ip systemctl stat cut sed awk` are present
  before sourcing the config, and refuses to run against a config that is not
  root-owned with mode exactly `640` or `600`.
- **Channel-drift recovery re-reads the upstream after teardown.** The link can
  move again during the up-to-15s AP shutdown, so the channel is sampled again
  before relaunching. Worst-case drift recovery is therefore ~23s (15s teardown
  + 8s `wait_for_ap`), not 8s.
- **Instance lock descriptors are scoped to the parent.** Both `create_ap`
  launch paths pass `9>&-`, and the watcher's `tail` coprocess is spawned with
  `8>&-`, so a surviving child cannot keep the lock held and make every later
  `start` falsely report "Another instance is running".
- **`fiero-prompt watch` sets the D-Bus address explicitly.** It exports
  `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus` instead of
  relying on `dbus-launch` or `systemctl --user import-env`. The
  `udev → systemd-run → su` chain hands over a stripped environment with no
  `XDG_RUNTIME_DIR`, which previously caused every notification to be dropped
  silently.
- **The watcher now runs `tail -n0 -F` as a coprocess**, not as the left side
  of a pipeline, so it can be killed on teardown. Previously a vanished D-Bus
  socket left the reader blocked on the idle event file while holding fd 8, so
  the `flock` was never released and no new watcher could ever start.
- **`restore_system_state` no longer matches its own process.** A `pgrep -f`
  self-match was fixed with an exact-PID exclusion (`grep -vxF`), so a running
  harness or the daemon itself is never counted as a leaked child.
- **Detection regexes are anchored and case-insensitive where appropriate.**
  Frequency parsing uses explicit digit classes; channel filtering and
  interface matching are anchored (`[[:space:]]$IF([[:space:]]|$)`) so
  `wlan1` cannot match `wlan10`.
- **`install.sh` guards against empty MACs** when building the client list, and
  both scripts `shopt -s nullglob` so an absent power-supply glob cannot be
  iterated literally.
- **`TimeoutStopSec` raised to 60s** in the unit, matching the 15s `create_ap`
  teardown plus the 2s force-kill plus descendant reaping.
- **Documentation corrections.** The udev rule matches `Mains|USB` and never
  matches on `ATTR{online}` — presence is read at runtime by `ac_online()`;
  drift polling is 1s while healthy (2s only during backoff); `TARGET_USER` and
  `TARGET_UID` consumer boundaries are now stated explicitly. See
  [ARCHITECTURE.md](ARCHITECTURE.md) and [SECURITY.md](SECURITY.md).

### Fixed
- **`fiero-prompt`'s `ac_online()` now honours `POWER_SUPPLY`.** The configured
  supply name was read but not actually used, so the configured value and the
  auto-detected fallback could disagree.
- **`${TARGET_USER:-...}` fallback applied** everywhere it is used, so an
  unset `TARGET_USER` can no longer produce an unquoted `chown root:`.
- **Phase 9c harness false failure and hang fixed.** The `/run/fiero-hotspot`
  fingerprint was missing size and mtime, so `stop` — which creates no new
  filenames on a repeat run — produced an identical fingerprint and the 9c.2
  positive control failed on every run after the first. The fingerprint now
  uses `find -printf '%p %s %T@\n'`, and a missing directory no longer aborts
  the harness under `set -euo pipefail`. The read-only subcommand probe also
  redirects stdin from `/dev/null`, since bare `mode` prompts interactively and
  blocked forever on the harness's inherited stdin.
- **Test coverage extended** across `test_harness.sh` and the bats suites:
  new daemon, prompt and CLI coverage for the link-state classifier, the
  snapshot/restore path, process-tree teardown, `is_create_ap_pid` rejection
  cases, watcher bus-loss recovery, and the phase 9 CLI dispatcher.

## [2.1.3] - 2026-09-28

### Fixed
- Fixed missing `STARTING` and `LIVE` desktop notifications by adding `--property=KillMode=process` to the udev `systemd-run` rule. Prevents systemd control-group teardown from terminating the detached `fiero-prompt watch` process when the prompt script exits.

## [2.1.2] - 2026-09-28

### Changed
- Documentation and template naming pass: prose references to the project now use
  `Fiero-Hotspot` consistently across `README.md`, `CONTRIBUTING.md`, `CHANGELOG.md`,
  `SECURITY.md` and the issue templates. The author copyright line, GitHub URLs and
  all command/path/flag strings are unchanged.

## [2.1.1] - 2026-09-28

### Fixed
- Added USB-C Power Delivery detection (`type=USB`) fallback across `install.sh`, `fiero-hotspot.sh`, and `fiero-prompt.sh` for laptops without dedicated `Mains` power nodes.
- Updated `99-fiero-hotspot.rules` to match `Mains|USB` power supplies and dropped the login-shell `-` from `su` to eliminate `.profile` execution overhead on power state changes.
- Added an immediate `ac_online` re-check prior to starting the systemd service in `fiero-prompt.sh` to prevent starting on battery when a prompt is answered after unplugging.

## [2.1.0] - 2026-09-28

### Fixed
- **The hotspot could not start at all in v2.0.0.** `CAP_SETUID` and `CAP_SETGID` were
  dropped from `CapabilityBoundingSet`, but `dnsmasq` drops to the `nobody` group/user.
  It aborted with `failed to change group-id to nobody: Operation not permitted`,
  `create_ap` never brought the AP up, and the unit exited 1 after `AP_START_TIMEOUT`.
  Both capabilities are restored, scoped strictly to `dnsmasq`; nothing in Fiero-Hotspot
  uses them. Everything else in the v2.0.0 bounding set stays dropped.
- `test_harness.sh` now starts `fiero-prompt watch` alongside the D-Bus monitor.
  Since v2.0.0 the daemon never touches D-Bus, so a bare `dbus-monitor` could never
  observe a `Notify` signal — the harness now exercises the real inotify path.

### Security
- Exposure score rises from **3.0 OK** to **3.4 OK**, caused solely by restoring
  `CAP_SETGID`/`CAP_SETUID` to the capability bounding set. They are required for
  `dnsmasq`'s drop to `nobody` and are used by nothing in Fiero-Hotspot itself. The score
  stays well inside the 5.0 ceiling enforced by `tests/in-container.sh`.

### Changed
- The plug-in and unplug timeout fallbacks are now symmetrical and configurable.
  `AUTO_START_ON_TIMEOUT` and `AUTO_STOP_ON_TIMEOUT` both default to `'true'`, and the
  installer asks for both (right after `AUTO_PROMPT`) instead of hardcoding the
  start behaviour to `'false'`. Configs written before this key existed keep the
  v1.5.0 behaviour (act on timeout) rather than silently going quiet.
- Only the unplug fallback can be disabled without a prompt: answering `n` to both
  installer questions writes `'false'` for both keys.

## [2.0.0] - 2026-09-27

### Fixed
- **The hotspot could not start in v1.5.0.** `PrivateTmp=false` together with
  `ProtectSystem=strict` made `/tmp` read-only, so `create_ap` could not create its
  working directory. `PrivateTmp=true` is back.
- Restored the `CAP_CHOWN` and `CAP_SYS_RESOURCE` capabilities (dnsmasq, and the PAM
  session used for desktop notifications) and dropped `RestrictRealtime=true`.
  *(Temporary Phase 1 measure — fully superseded by the decoupled IPC architecture
  below: those capabilities are dropped permanently and `RestrictRealtime=true` is
  restored.)*
- `create_ap` can write NetworkManager's `unmanaged-devices` setting again
  (`ReadWritePaths=-/etc/NetworkManager`).
- Stopping the hotspot waits for `create_ap` to finish its own cleanup. Before,
  Fiero-Hotspot deleted `create_ap`'s temp files right away, which could leave
  `ip_forward` enabled after the hotspot was off.
- Fiero-Hotspot only manages its own `create_ap`. It no longer deletes other tools' `ap*`
  interfaces or `/tmp/create_ap*` directories, and refuses to start when another
  `create_ap` already runs on the interface.
- A hotspot that `create_ap` started with `--no-virt` (no `ap*` interface) is no longer
  torn down as "failed to start".
- `clients` never listed any device: `iw` prints `signal:  <tab>-45 [...] dBm`, which the
  old pattern did not match. It now also works with the service's private `/tmp`.
- Unplugging the charger while the "Start?" prompt is open now cancels that prompt.
- A failing `iw dev <iface> link` (driver reset, card removed) counts as disconnected
  instead of looping forever.
- `sudo fiero-hotspot stop` while the service is running now goes through
  `systemctl stop`, so the unit state stays correct.
- `help` and `version` work without root, a config file, or `create_ap` installed.
- The installer validates the sudoers rule *before* putting it in place, so a bad rule
  can no longer break `sudo` for the whole system.
- The test harness no longer reports PASS when the hotspot start/stop was skipped (it
  now exits 2, "incomplete"), and warns when the installed copy differs from the
  repository. `audit.sh` no longer says "Zero defects" when checks were skipped.

### Security
- The WPA passphrase is passed to `create_ap` through a root-only config file instead
  of the command line, so local users can no longer read it with `ps`.
- **Complete removal of PAM session jumping from the root daemon.** The daemon no
  longer runs `sudo -u $TARGET_USER notify-send`; desktop notifications are emitted
  by an unprivileged event watcher reading `/run/fiero-hotspot/events`.
- Re-enabled `NoNewPrivileges=true` and `RestrictRealtime=true` in
  `fiero-hotspot.service` (both previously omitted for the PAM hop).
- Reduced `CapabilityBoundingSet` to the network essentials
  (`CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE`), dropping `CAP_SETUID`,
  `CAP_SETGID`, `CAP_KILL`, `CAP_DAC_OVERRIDE`, `CAP_SYS_RESOURCE`, `CAP_CHOWN` and
  `CAP_AUDIT_WRITE`.
  *(The `CAP_SETUID`/`CAP_SETGID` drop broke startup — fixed in `[2.1.0]`.)*
- Exposure score improves from **4.2 OK** to **3.0 OK**
  (`systemd-analyze security`).

### Changed
- If nobody answers the "Start?" prompt, the hotspot is **not** started anymore. Set
  `AUTO_START_ON_TIMEOUT='true'` in `/etc/fiero-hotspot.conf` for the old behaviour.
- The installer refuses to run from a root shell, offers to keep an existing config,
  asks which interface to use when there are several, and rejects SSIDs/passphrases
  that `create_ap`'s config parser would change (backslashes, surrounding spaces).
- `uninstall.sh --keep-config` keeps `/etc/fiero-hotspot.conf`.
- Replaced the synchronous `notify()` in the root daemon with an atomic state snapshot
  (`/run/fiero-hotspot/state`) and a kernel-inotify event stream
  (`/run/fiero-hotspot/events`, `STATE|MSG|CHANNEL|TS` records). `/run/fiero-hotspot`
  is now mode `0755` (IPC files `0644`); the passphrase file stays `0600`.

### Added
- `.gitattributes` (LF line endings on every platform) and `.editorconfig`.
- This changelog.
- Detached unprivileged event watcher mode in `fiero-prompt.sh` (`fiero-prompt watch`):
  tails the daemon's event stream via `tail -n0 -F` and raises desktop notifications
  with state-based urgency; one flock-guarded instance per user session, spawned
  automatically by the first prompt run.

## [1.5.0] - 2026-09-23 (not tagged)
- systemd sandbox changes (`PrivateTmp=false`, `RestrictRealtime`, fewer capabilities)
  and client lease visibility.

## [1.4.1] - 2026-09-23
- See the [GitHub release](https://github.com/Fiero1186/Fiero-Hotspot/releases/tag/v1.4.1).
