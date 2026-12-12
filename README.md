AsteroidOS build system
=======================

[AsteroidOS](http://asteroidos.org) is a free and open-source smartwatch platform based on OpenEmbedded, libhybris and Qt5.

You can fully build a flashable image from source with the following commands, but be careful it will take several hours:

    . ./prepare-build.sh <your machine id, e.g., dory>
    bitbake asteroid-image

For more information report to [the documentation](https://asteroidos.org/wiki/documentation/).

Local BolideOS beluga build
--------------------------

The configured build at `/mnt/code/sources/bolideos/asteroid` targets the OPPO
Watch (`beluga`) and includes the sibling `meta-bolide` layer. Build it with:

```bash
bash ./build-beluga.sh
```

The wrapper uses the Ubuntu 24.04 environment described by `Dockerfile` through
rootless Podman, with four CPUs and a 10 GB memory limit. Build configuration
lives in `build/conf/`; `build/build-beluga.log` contains the latest build log.
Images are produced under `build/tmp/deploy/images/beluga/`. A successful build
does not establish that an image is safe to flash or that a battery-life target
has been met.

Keep one downloads directory and one reusable shared-state cache under
`build/`. `rm_work` removes completed recipe work while retaining reusable
packages and shared state. Stable image names prevent timestamped image copies
from accumulating. Do not copy build trees, caches, images or binary backups.
Preserve source changes, device exports and other user data.

Use `oe-workdir` symlinks to inspect outputs, not as a CMake build directory.
Qt MOC can cache relative includes that fail when the build resumes at the
canonical Yocto path. If this happens, regenerate the CMake cache and MOC
outputs at the recipe's actual build path.

The built image pair is:

- `build/tmp/deploy/images/beluga/asteroid-image-beluga.rootfs-current.ext4`
- `build/tmp/deploy/images/beluga/zImage-dtb-beluga.fastboot` (a symlink, not an
  additional image copy)

The build wrapper publishes the `*-current` names as hard links to BitBake's
latest deploy files. The aliases do not create duplicate image copies.

## Beluga verification and qualification

The canonical battery and data-safety roadmap is
[`../BATTERY_PLAN.md`](../BATTERY_PLAN.md). A normal/intermediate build must pass
the read-only artifact check:

```bash
./scripts/verify-beluga-artifacts.sh
```

Source/build entrypoint verification also runs the retained-frame safety guard:

```bash
./scripts/verify-beluga-build-entrypoints.sh
```

It checks the full pinned Beluga 4.9 kernel source when the canonical BitBake
work tree exists. Without that tree it explicitly reports the DT-recipe-only
scope; it never enables or installs a retained display path.

This verifies the rootfs package manifest, effective kernel config, service
masks/enablement in the correct system/user manager, the revision file and
dirty state, and a byte-for-byte match between the Android boot payload and the
rootfs kernel/deployed initramfs. It also enforces the disabled-not-masked
subsystem graph: optional radio, sensor, audio, feedback, MPRIS and OBEX units
must have no wants/default links, while only the permanent manager masks remain.
Intermediate mode reports dirty source and a missing Week profile as warnings;
it is suitable for focused testing, not a battery claim.

For a qualification or deployment candidate, use the strict check:

```bash
./scripts/verify-beluga-artifacts.sh --qualification
```

Strict mode requires a paired source fence and rejects old kernel defaults,
service-policy drift, the removed generic Android BT/GNSS/HAL helpers, a legacy
wake-lock suspend helper, or a missing/invalid Week profile. Dirty repositories
and base-revision drift remain provenance fields; they are accepted only while
the paired before/after source fence is unchanged.

The fresh image must provide the Lipstick notification directory without
SQLite database, WAL or SHM files, and its opkg file list must not own those
paths. This verifies the clean restore destination; it does not make an
in-place upgrade safe on a watch where an old package owns live data.

The complete ordered candidate sequence is represented by
`beluga-final-gate.sh`. Inspect it without running tests, BitBake, or device
commands:

```bash
./scripts/beluga-final-gate.sh --print-plan
```

Execution is blocked unless the first argument is the exact `SOURCE_FROZEN`
token:

```bash
./scripts/beluga-final-gate.sh SOURCE_FROZEN \
  --serial DEVICE_SERIAL \
  --archive /verified/export/fresh-beluga-data.tar
```

`--archive` must name a new path at startup; the archive and checksum sidecar
must not already exist. The gate records actual base/dirty Git provenance,
captures a deterministic tracked+untracked source fence before the first test,
and compares a second manifest after build/verification/flash dry-run. Dirty
authored repositories and base-head drift are evidence, not an automatic
rejection; any source path, byte, mode or symlink change during the gate is.
After the clean image verifies, the gate creates the new archive with the safe
ADB exporter and re-verifies it. It then verifies the same watch identity,
transitions that exact serial from ADB to Fastboot with bounded waits, enforces
the fresh age bound and runs the serial-bound flash dry-run. The flash helper
still never reboots and every Fastboot `getvar` has a 15-second default bound.
After the dry-run the gate returns the same serial to verified ADB mode, with an
exit trap providing the same recovery on failure. If ADB or Fastboot is
unavailable, the built evidence remains but no flash follows. The final fenced
manifest, checksum, provenance and gate log are copied under
`build/final-gate-evidence/`. The runner never passes `--execute` to the flash
helper. Omit `--intermediate` for qualification.

Shell integration is gated by both `tst_powerddisplayadapter` and a separate
C++ contract test under `scripts/tests/powerd-display-contract`. The latter
feeds the real `bolide-powerd/src/org.bolideos.powerd.xml` into the shell
transport's introspection parser and verifies the exact display method,
argument, output and signal signatures. The gate also rejects remaining
production-shell MCE interfaces/types instead of adding an MCE fallback.

## Read-only Beluga power snapshot

`capture-beluga-power-state.sh` is the read-only Phase 0 companion to
[`../BATTERY_PLAN.md`](../BATTERY_PLAN.md). It creates one timestamped,
permission-restricted directory with text evidence, a tabular manifest and
SHA-256 sums:

```bash
./scripts/capture-beluga-power-state.sh \
  --adb-serial DEVICE_SERIAL \
  --output-dir /verified/beluga-diagnostics
```

It selects the exact ADB serial among other connected devices, requires
Beluga/root/matching `ro.serialno`, and only runs bounded `exec-out` reads.
Captured evidence includes the measured USB/`78d9000.usb` and UDC/OTG state,
WCNSS/modem subsystem state, `cyttsp` `3-0024` touch runtime/easy-wake state,
wakeup/suspend sources, power supplies, CPU/cpuidle, regulator and RPM
evidence, selected clock lines, and eMMC/GPU runtime nodes. It records missing
paths and per-node timeouts without aborting the rest of the capture.

The command never stops/starts a service and never writes sysfs, runtime PM,
clock, USB, charger, autosleep, wake-lock, regulator, mount, module or D-Bus
control state. It does not collect home contents, SSH data, databases,
process arguments, journal bodies, or all `getprop` values. Optional host
`--rootfs`, `--boot`, `--image-manifest`, and `--kernel-config` arguments add
hash-only image provenance.

Preview the fixed command catalog without issuing ADB:

```bash
./scripts/capture-beluga-power-state.sh \
  --adb-serial DEVICE_SERIAL \
  --dry-run
```

For a transient text bundle rather than a retained directory, use `--stdout`.
This is a manual before/after snapshot tool, not a polling mechanism for a
168-hour qualification run.

### Boundary power and performance accounting

For a screen-off drain investigation, take two captures on the same watch
and boot. After the start capture returns, unplug and briefly wake the
watch to log an unplugged reading, then let it sleep. Avoid ADB and Wi-Fi
polling during the interval. Wake it again just before reconnecting to
log the last unplugged reading. Run these commands at their respective
boundaries:

```bash
# Start, while connected:
./scripts/capture-beluga-power-state.sh --adb-serial 231aef53 --attribution \
  --output-dir /verified/beluga-diagnostics

# End, after the final unplugged reading and reconnection:
./scripts/capture-beluga-power-state.sh --adb-serial 231aef53 --attribution \
  --battery-history-hours 72 --output-dir /verified/beluga-diagnostics

# Host only; substitute the two exact directories printed above:
python3 scripts/compare-beluga-power-state.py /verified/beluga-diagnostics/START \
  /verified/beluga-diagnostics/END
```

For the steps-only target, run with Week applied and background HR off.
Start below 100%, keep the dedicated hardware counter enabled, and use at
least 48 hours between unplugged gauge observations. Verify a recent hardware
step baseline before starting and a positive step delta before reconnecting;
keep screen interactions to the boundaries. Before unplugging, run
`python3 scripts/compare-beluga-power-state.py --steps-only-preflight START`
and proceed only if the capture is recent and reports `ready_at_capture`.
After reconnecting, run the same offline comparator with `--steps-only START END`.
It checks the policy, sole step lease, unchanged boot
and daemon invocations, matching installed executable/library hashes,
unchanged user-manager and shell invocations (a reset `NRestarts=0` is not
continuity evidence),
matching powerd/SensorFW counts with a durably committed baseline at both
boundaries, counter advancement, unplugged records, and
APSS XO-off residency. It checks optional consumer units, Android service
states and loaded modules at both boundaries. This proves neither radio
rail collapse nor continuous absence of activity; an unresolved PIL state
is reported as such, never rewritten to `OFFLINE`.
The result distinguishes a window within 0.1 percentage points/hour from
one that is above the target or indistinguishable at whole-percent gauge
resolution. Missing evidence and an unchanged gauge are not passes.
Repeat matched runs to qualify the target: the comparator can't establish
unrecorded screen/charger activity, absence of external polling, or actual
button-to-visible-face latency from two snapshots.

For the required steps plus periodic-HR workload, keep the same boundary
procedure but use
`--steps-ten-minute-hr-preflight START` and
`--steps-ten-minute-hr START END`. This mode requires Week, the dedicated
step lease and the exact 600-second ten-minute-burst policy. It permits only
the matching HR lease at a boundary and rejects a regressed/missing accepted
HR timestamp, while separately reporting that the two-boundary capture does
not establish the 90-95% valid-window rate. Use the 24-hour/168-hour
qualification evidence for that rate; a miss-only worn trial is not a pass.
For an explicitly short 3-4 hour unplugged engineering observation, add
`--engineering-4h` to the two-boundary comparator. Its result is only a
whole-percent extrapolation and is never 0.1%/hour acceptance.
`scripts/run-beluga-zero-poll-gate.sh start` verifies the exact connected
preflight and then exits; the host performs no ADB, Wi-Fi or UI polling until
the matching `end` command is run after one physical end-boundary wake and
one reconnection. This wrapper does not replace the independent physical
watchdog/recovery requirement.
For the user-directed 3-4 hour estimate, pass
`--engineering-4h` to the end command. Its extrapolation is labeled as
engineering evidence, never 0.1% acceptance; an unchanged whole-percent
gauge remains inconclusive.
When a retained-manifest run has an altered end sequence, the detached
comparator retains protocol truth instead of repairing it. It selects the
longest timestamped, non-charging/unconnected period as the diagnostic
sample, reports every shorter boundary period separately, and emits a
`diagnostic_estimate_only_nonqualifying` result with whole-percent bounds.
The original sequence remains `invalid_multiple_boundary_actions`; APSS
XO-off and suspend counters are end snapshots only unless a comparable
retained start counter exists. One final reconnect can make the retained
history readable, but it cannot make the protocol valid or turn the
extrapolation into acceptance.

`--attribution` adds CPU and per-process CPU time, idle/frequency residency,
interrupts, scheduling, storage I/O, network and memory counters when the
kernel provides them. Process labels are short kernel names, not command
lines. The existing suspend, wake-lock, RPM, runtime-PM and hardware
snapshots are paired with powerd's display, profile, step/HR policy and
subsystem diagnostics. D-Bus queries in this mode cannot activate a service.
No daemon, tracing session, or sampling timer is left on the watch.

Native-MCE attribution also records the unique system-bus owners of powerd,
the MCE compatibility name and the compositor, plus suspend-service state.
The kernel autosleep setting, supported suspend states and held wake locks
are read alongside the suspend counters.
`GetCurrentState` preserves lifecycle demand/veto and kernel power-supply
observer diagnostics; `GetBatteryHealth` preserves the cached gauge readings.
These are bounded boundary reads, not a new battery poll or a calibrated
current measurement. A masked MCE unit alone does not prove native ownership,
and a blank display alone does not prove APSS suspend.

The offline JSON report ranks changes in comparable counters, marks
missing or reset sources, and uses only timestamped, non-charging,
disconnected battery entries before the observed reconnect. It reports
the sample gaps and how much one whole percentage point changes the
hourly estimate. Counter deltas span the capture boundaries, so they can
include preparation and reconnect overhead; they show activity, not
per-component current draw or time to a visible frame. Processes that
exit between captures cannot be attributed by name. Compare matched
steps-only and steps-plus-occasional-HR runs; the collector does not
change health settings.

Attribution captures also pin the Beluga suspend
`last_failed_dev`/`last_failed_errno`/`last_failed_step` tuple. The
offline comparer preserves those values in the raw capture but exposes
them as interval evidence only after the matched `suspend.fail` counter
advances. A stale tuple with no failure delta is suppressed; an advanced
failure with missing pins is reported as unattributed. The JSON keeps
the USB/ADB boundary observations separate from persisted detached
battery history and records zero in-window captures. A targeted next
kernel candidate is eligible only after a positive comparable failure
delta, a complete pinned tuple, and one proved disconnected history
window; it targets that device/step/errno and never implies removing a
feature or power owner.
For the exact Beluga `78d9000.usb/-16/freeze` tuple, both boundaries
remaining `CONFIGURED` with charger connection classifies the retained
failure as `connected_usb_ebusy_freeze`, not as a detached USB-LPM
candidate. A kernel action still requires a newly advancing failure
counter, the complete tuple, and a proved disconnected interval.

## Read-only post-flash SensorFW acceptance

After the coordinator deploys and verifies a fresh candidate, run the four
phases of `assert-beluga-sensorfw-acceptance.sh` against the exact watch serial:

```bash
./scripts/assert-beluga-sensorfw-acceptance.sh \
  --adb-serial 231aef53 \
  --state-dir /verified/beluga-sensorfw \
  --phase preflight
```

All phase invocations use the same evidence directory:

1. `preflight` records the Week profile, SensorFW and lease state, MCU
   transport, and a timestamped raw step baseline while no HR burst is active.
2. Walk with the display off between captures. After 60-900 seconds of boot
   uptime and a step logger sample, `display-off` requires the same boot, powerd and
   SensorFW invocations and dedicated step lease, a verified blank display,
   and advancing raw SensorFW timestamp and matching committed powerd count.
   No raw advancement, a powerd mismatch, and an uncommitted count are
   reported separately. An attached control is not evidence of suspend.
3. The coordinator performs and verifies the reboot, then restores bounded ADB
   access. `post-reboot` requires SensorFW rediscovery, a changed boot ID, and
   a timestamped hardware count matching a new powerd observation. A saved
   pre-reboot total alone does not establish hardware continuity.
4. Only after a human has confirmed continuous skin contact, `hr-window`
   requires exactly one quality-zero `sensorfw` sample, no miss or duplicate,
   at most two correlated attempts with one retry, and verified release of
   every heart-rate lease. Live HR observation is refused unless the command
   also carries `--human-contact-confirmed`.

Invoke each phase by replacing `--phase preflight` with the next named phase.
Every ADB/sysfs/D-Bus read is capped at eight seconds. The script never
executes an ADB shell mutation, never blanks the display and never reboots;
those transitions remain explicit coordinator responsibilities. Each output
prefix is one-shot and permission-restricted, so a completed or partial phase
cannot be silently replayed over existing evidence. `GetCurrentState`,
`GetSensorDiagnostics`, profile/health policy, D-Bus ownership, the SensorFW
MCU nodes and raw IIO buffers must all agree before a phase passes. Simulated
or sysfs-backed samples are rejected. A `no_contact` outcome is retained as a
miss; it is never converted into success or retriggered by this script.

The first safe candidate sequence can stop after `preflight`, the externally
owned display-off transition plus `display-off` evidence, and the later
second-reboot package. Do not enter `hr-window` from a step-continuity run.

Preview the complete assertion catalog without connecting to ADB:

```bash
./scripts/assert-beluga-sensorfw-acceptance.sh \
  --adb-serial 231aef53 \
  --state-dir /verified/beluga-sensorfw \
  --phase preflight \
  --dry-run
```

Run all four phases plus the fail-closed fixtures without a watch:

```bash
./scripts/tests/test-assert-beluga-sensorfw-acceptance.sh
```

## Beluga runtime qualification

`qualify-beluga-runtime.sh` owns the real-device runtime matrix only. It
reuses `capture-beluga-power-state.sh` for boundary evidence, hashes candidate
artifacts supplied by the separate build/artifact owner, and never builds or
flashes an image.

The script is permanently limited to watch `231aef53` (HW ID 10). `3B`,
`PMA110` and any other serial are refused. The default is read-only state
assertion; `--dry-run` is stricter and issues no ADB command. Hardware identity
is read from `oppo.hw_id` first. Only when that property is empty does the
runner accept exactly one `/proc/cmdline` `oppo.hw_id=10` (or equivalent `a`/`A`)
token; a wrong property, wrong cmdline value, missing token, or duplicate token
fails closed:

```bash
./scripts/qualify-beluga-runtime.sh \
  --adb-serial 231aef53 \
  --scenario daily \
  --duration-seconds 60 \
  --dry-run \
  --output-dir /verified/beluga-runtime
```

Supported state assertions are `strict`, `daily`, `steps`, `steps-10m-hr`,
`hike`, `hike-integration`, `reboot`, `lease-expiry`, `pil-offline`,
`touch-recovery`, `charger-restore`, `suspend-residency`, `usb-reconnect`,
`short-drain`, and `final`.
Read-only default runs require the scenario to already be applied. Any state
transition, including profile/health policy, the two reboot cycles, the
5-second expiring lease, complete Wi-Fi/audio or touch bundle start-stop,
charger `input_suspend`, or physical USB reconnect accounting, requires
`--execute`.

Execution additionally requires the external candidate/independent-recovery
record:

```ini
version=1
product=beluga
serial=231aef53
candidate_id=verified-integrated-candidate
candidate_deployed=1
collector=on-watch-battery-observation-and-storage
watchdog=armed
no_adb_recovery=1
expires_unix=1790000000
```

`candidate_deployed=1` means the coordinator has verified that the integrated
candidate is already deployed. The token must match `--candidate-id` and the
run must supply rootfs, boot, package-manifest, effective-kernel-config and
source-revision files. The script hashes those files but never changes them.
The token is not a substitute for physically arming the external collector and
watchdog. The default user-accessible recovery path to arm is physical
Fastboot-menu entry. In-tree Beluga documentation gives only
`adb reboot bootloader`; externally documented AsteroidOS Beluga recovery
evidence relayed on 2026-11-21 describes using the bottom button for a
power-on/hard-reset, holding up to ten seconds until reboot, immediately
pressing the upper/top-right button during boot, cycling with the top button
to `Fastboot`, then selecting with the bottom button. Record it as a documented
candidate only: demonstrate the exact sequence once on the target watch before
qualification, and do not transfer another model's sequence. Keep USB and the
verified pre-run archive available, but do not invoke or perform a recovery
write during a successful run.

```bash
./scripts/qualify-beluga-runtime.sh \
  --adb-serial 231aef53 \
  --scenario charger-restore \
  --candidate-id verified-integrated-candidate \
  --duration-seconds 600 \
  --rootfs /verified/candidate/rootfs.ext4 \
  --boot /verified/candidate/zImage.fastboot \
  --image-manifest /verified/candidate/rootfs.manifest \
  --kernel-config /verified/candidate/kernel.config \
  --source-revisions /verified/candidate/source-revisions.tsv \
  --recovery-file /verified/candidate/recovery.token \
  --execute \
  --output-dir /verified/beluga-runtime
```

Every executable action has a bounded timeout and an exact restoration/readback
gate. Temporary health profiles preserve the watch's original retention days,
and the runner refuses a policy change if that value cannot be verified.
The allowlist is limited to powerd profile/health/workout/lease methods,
the complete `bolide-subsystem@wifi`, `@audio` and `@touch` bundles, the
single charger leaf `input_suspend`, and a bounded system reboot. Touch
discovery is read-only: it enumerates
`/sys/bus/i2c/drivers/cyttsp5_i2c_adapter/*`, requires exactly one child,
checks all easy-wake/gesture/sleep attributes plus the matching driver uevent,
and resolves the child below `/sys/devices`. It requires gesture `0x01`.
`easy_wakeup_enable` is never shell-written by this tool; start/stop goes
through the production touch bundle only while display is verified ON. The
runner introspects `/org/bolideos/powerd`, locates the interface that contains
the complete `GetDisplayState()->s`, `SetDisplayPolicy(s)->s`,
`RequestDisplayState(b)->s`, acquire/renew lease `(s,i)->s`, release lease
`(s)->s`, and `DisplayStateChanged(s)` contract (regardless of interface
spelling). The touch scenario verifies acquisition and expiry of a short
display-input lease. `touch-recovery` and the full `final` run fail if the
contract is absent or split across interfaces. The native gate separately
requires `com.nokia.mce` to be owned by that same powerd connection while the
MCE daemon unit remains masked.
Acquisition requires `outcome:"applied"`, a lease ID and positive expiry, then
live readback of that lease. Cleanup requires applied blank policy and no
leases. Each `dbus-send` uses a different connection, so the shell runner
never attempts to release the old caller's lease. Explicit release needs a
client that keeps its D-Bus connection open from acquisition through release.
An unknown or malformed acquisition is never a successful qualification.
Unrelated powerd methods, including future or existing legacy-health import
methods, are deliberately ignored by this qualification gate.
It never stops ADB, `user@1000`, or Android init; never unmasks or starts the
rollback MCE package; never removes a wake
lock, PMIC wake, regulator or watchdog; and never erases, formats or touches
bootloader/system/vendor/recovery/persist/cache.

The defaults/acceptance thresholds come from `BATTERY_PLAN.md`:

- 24 h each for strict, daily, steps-only and steps+ten-minute-HR states.
- 2-4 h hikes with recording continuing after the fitness UI is closed.
- At least 97% APSS suspend residency; 99% preferred.
- 90-95% valid, non-duplicate ten-minute resting-HR windows.
- No unclassified repeating wake faster than ten minutes.
- Step counter monotonicity across two bounded reboot cycles.
- A 5-second qualification lease expires with no pending sensor state; cleanup
  verifies expiry rather than attempting release from a different D-Bus sender.
- Exactly 100 physical USB/ADB disconnect/reconnect cycles with monotonic
  uptime, no watch reboot, and exact-serial root ADB after every return.
- A staged `short-drain` estimate run only after UI visibility has been
  accepted: 60 seconds display-on with interaction/scrolling every 15 minutes,
  for one to four hours with the USB cable and charging physically disconnected.
  The runner records boundary-only ADB use, start/end percentage, duration and
  the exact manual workload.
- Primary final acceptance is 168 uninterrupted, charge-free hours with
  valid start/end on-watch battery percentage and the watch still operational
  at the end. This proves observed endurance only, not calibrated current or
  energy. The 1.79 mA HWID-10 limit and 1.5 mA reserve remain optional
  laboratory-meter qualification values.

Shorter runs are marked `PARTIAL`, including USB smoke runs. For
`touch-recovery`, provide `--manual-result` with `button_wake=pass`,
`alarm_wake=pass`, and `touch_recovery=pass` plus matching serial/candidate
identity. The evidence records the original touch bundle state, start/stop
state/reason files, native powerd DisplayState and the original-easy-wake
restoration. The `hike` scenario requires matching
`fitness_ui_closed=pass` and `recording_continued=pass`.

For `short-drain`, provide `--connection-mode detached` and a matching
`--manual-result` containing `ui_visible=pass`,
`shell_visible_accepted=pass`, `fitness_visible_accepted=pass`,
`charging_control=disconnected`, `charger_disconnected=true`,
`wake_on_seconds=60`,
`interaction_seconds=60`, `interval_seconds=900`, matching
`workload_duration_seconds`, `adb_polling_status=none-during-run`,
`timer_behavior=none|observed`, and `timer_notes`. During or after the run,
record `completed_interaction_windows`; the pre-run result does not need it
yet. When launch is delayed until after the coordinator confirms physical
charger removal, add `--already-detached` plus fresh
`start_battery_percent` and `start_unix_ms` fields recorded immediately before
unplugging. That mode verifies the exact ADB serial is absent before the timer
and performs no start-boundary ADB command. Without `--already-detached`, the
runner instead requires the powerd display state to be applied and ON, then
waits for the exact ADB serial to disappear. Both modes perform no ADB command
during the detached interval. The runner emits
`54-short-drain-estimate.tsv` with percentage change and elapsed time from
the first and last non-charging, disconnected entries in `GetBatteryHistory`,
not the gauge value after reconnecting. Wake the screen once at the end while
it is still unplugged so powerd records an endpoint close to reconnection.
The estimate includes observed drop/hour and a linear 168-hour/runtime
projection, plus separate
`55-short-drain-timers.tsv` timer observations and
`57-short-drain-history-summary.tsv` persisted disconnect, screen-on and
reconnect counts from `GetBatteryHistory`. Every projection field is
explicitly `estimate-non-proof` and cannot substitute for the separate no-ADB
168-hour observation; uncertainty remains high because battery percentage is
coarse and the short linear sample does not model later drain or battery
nonlinearity.

The `final` scenario requires a matching `--manual-result` whose
`wake_review=pass` resolves every unclassified repeating wake. The runner
records start/end battery percentage through its boundary state captures and
requires at least 604800 seconds, a positive non-charging end state and no
percentage rebound. Periodic physical-display or local-log checkpoints may be
retained separately when they do not reconnect ADB or Wi-Fi. A calibrated
`--collector-result` is optional laboratory evidence: if supplied, it must have
the same serial, candidate, `run_id`, timestamps and at least 604800 seconds,
with recomputed `average_discharge_ma` at or below 1.79. The run ID and
boundary timestamps come from `00-plan.txt`; supplied collector evidence is
rejected if it belongs to another run or misses the 300-second boundary
window. Let the tool take its start capture, disconnect ADB, Wi-Fi and charging
for the complete run, then reconnect only for the bounded end capture. If
exact ADB does not return, use the pre-confirmed physical recovery path, never
adbd as the recovery agent.

The read-only final service audit accepts the Beluga HWID-10 boot argument
only when the property is empty and the argument is unique. It normalizes the
audit identity to `10`, accepts powerd's `A` battery revision for that hardware,
and reads the pinned kernel's complete suspend counters from debugfs when
available. Missing or malformed counters are not treated as zero.

After the coordinator confirms that an integrated candidate was freshly
deployed, run the bounded post-flash hike gate with
`--scenario hike-integration` and `--execute`. It defaults to 120 seconds and
is capped at 600 seconds. The runner starts `hike` through production system
D-Bus, discovers the loaded fitness UI through `/proc/*/maps`, sends `SIGTERM`
only to those exact numeric PIDs, then proves the same recoverable powerd
session keeps advancing with its step/HR/GNSS/barometer leases. It stops the
workout, waits for the completed persisted state, verifies `GetWorkout`
session/sample schema and readback, rejects duplicate session/sample
identities and any simulated/synthetic provenance, and proves every captured
lease/subsystem owner is gone. It also requires a single matching record in
recent history. It never restarts or name-kills the UI and never falls through
to a manual pass if readback or lease release is incomplete. A dry run is safe
and issues no ADB:

```bash
./scripts/qualify-beluga-runtime.sh \
  --adb-serial 231aef53 \
  --scenario hike-integration \
  --duration-seconds 120 \
  --candidate-id verified-integrated-candidate \
  --rootfs /verified/candidate/rootfs.ext4 \
  --boot /verified/candidate/zImage.fastboot \
  --image-manifest /verified/candidate/rootfs.manifest \
  --kernel-config /verified/candidate/kernel.config \
  --source-revisions /verified/candidate/source-revisions.tsv \
  --recovery-file /verified/candidate/recovery.token \
  --dry-run \
  --output-dir /verified/beluga-runtime
```

Remove `--dry-run` and add `--execute` only after the coordinator's deployed
candidate attestation is present in the recovery token. The fitness UI must be
launched once before the gate begins; the runner records and closes its exact
PID(s).

Run the isolated fake-device coverage with:

```bash
./scripts/tests/test-qualify-beluga-runtime.sh
```

The offline archive creator accepts a quiesced, root-relative export:

```bash
./scripts/create-beluga-data-archive.sh \
  --source-root /verified/export/staging \
  --archive /verified/export/beluga-data.tar \
  --serial DEVICE_SERIAL
```

When the watch is root-reachable only through ADB, the export helper performs
the same manifest and checksum work directly. `--adb-serial` selects one exact
device row among any other connected devices. The selected row must appear
exactly once and be in `device` state; unrelated phones are ignored. The helper
also requires Beluga/root ADB and stops/restarts only writer services that were
active. The set includes `timed-qt5.service`, which is queried and controlled
through the existing `/run/user/1000/bus` with `busctl`. Timed is stopped
before the system user-manager unit and restarted after it, with bounded
ActiveState checks before manifest generation and on both sides of tar
streaming. Transitions and unknown states do not qualify as quiescent. Restore uses
the same ordered writer control. Its manifest script and exact member list are
pushed as `0600` files to unique `/dev/shm` names; binary output uses
`adb exec-out`, and both remote files are removed on every exit:

```bash
./scripts/export-beluga-data-adb.sh \
  --adb-serial DEVICE_SERIAL \
  --archive /verified/export/beluga-data.tar \
  --execute
```

The dry-run is read-only. Do not run the writer-stop path on the legacy
Lipstick build that owns the notification DB/WAL/SHM and lacks a verified
graceful exit. A consistent copy of those three files is useful for the
notification restore but does not replace a fresh, quiescent full data export
or independent recovery proof before flashing.

The shared data policy includes `home/ceres`, the root Bolide config/data
paths, root and SSH server keys/config, Bluetooth, PulseAudio state,
`data/local`, and `persist`. It excludes caches and journals and does not export
all `/etc`, `/var`, package state, or service masks. Under `etc/ssh`, only
watch-owned host keys and the local `sshd_config` remain; `moduli`,
`sshd_config_readonly`, `ssh_config.d`, and `sshd_config.d` are excluded.
Data member paths and symlink targets may contain `:` for addresses such as
Bluetooth MAC directories; policy roots themselves remain strict colon-free
paths.

The flash helper is strict by default, dry-run by default, and requires a
serial-bound, checksum-verified data archive:

```bash
./scripts/flash-beluga-data-safe.sh \
  --serial DEVICE_SERIAL \
  --archive /verified/export/beluga-data.tar \
  --source-fence /verified/final-gate/source-fence.tsv \
  --execute
```

`flash-beluga-data-safe.sh` verifies the Beluga product, unlocked state,
serial, image fit, source fence and both artifact hashes immediately before
flashing. Its only flash
targets are `userdata` and `boot`; it does not erase, wipe, format, reboot, or
touch bootloader/system/vendor/recovery/persist/cache. After controlled boot and
basic input/charging/storage checks, use the matching restore helper. SSH and
ADB are explicit, mutually exclusive transports:

```bash
./scripts/restore-beluga-data.sh \
  --transport ssh \
  --serial DEVICE_SERIAL \
  --host root@WATCH \
  --archive /verified/export/beluga-data.tar \
  --stop-writers \
  --execute
```

```bash
./scripts/restore-beluga-data.sh \
  --transport adb \
  --adb-serial DEVICE_SERIAL \
  --archive /verified/export/beluga-data.tar \
  --stop-writers \
  --execute
```

Intermediate real-device delivery may add `--intermediate` to the flash
command. This switches only the artifact policy: the serial-bound archive,
rootfs/boot/initramfs pairing, hash, fit, product, serial, unlocked and
two-partition allowlist gates remain mandatory. Qualification delivery omits
the flag and stays strict.

Run the archive/ADB/fastboot/restore fake-device checks locally with:

```bash
./scripts/tests/test-beluga-tools.sh
```

The final gate also extracts the built `bolide-powerd` and
`bolide-power-config` IPKs and executes their `prerm` scripts with a fake
`systemctl`. Both successful stop/disable and propagated command failures are
verified before the kernel and image build.

Battery qualification must not keep ADB, SSH or Wi-Fi polling the watch. Use
the local persistent/ring data only at run boundaries and treat the complete
168-hour charge-free, on-watch battery-percentage observation on the exact
verified image as the primary acceptance test. Label it observed endurance;
do not convert it into a calibrated current claim without separate calibrated
laboratory evidence.

After a successful build, and only while no build is using the shared cache,
preview obsolete shared-state entries with:

```bash
printf 'n\n' | python3 src/oe-core/scripts/sstate-cache-management.py \
    --cache-dir build/sstate-cache --stamps-dir build/tmp/stamps
```

Inspect the candidates before rerunning with `-y` instead of the piped answer.
Stamp-based retention includes native, cross-toolchain and shared dependencies;
do not filter cache entries by device name. If another build uses this cache,
include its stamps with an additional `--stamps-dir` or postpone cleanup.
Preserve downloads and stamps. If hash equivalence is enabled in a future
configuration, reassess whether this utility retains equivalent hashes safely.

The initial cleanup reclaimed 24.8 GiB, leaving about 7.9 GiB of reusable shared
state. Forced rootfs/image assembly then succeeded using existing packages
without compiling dependencies, and a normal repeat build also succeeded.
This procedure does not require cleaning the build tree or backing up binaries.

## Watch clock and time zone

The Beluga RTC is read-only and nothing on the watch saves the time, so the
clock restarts at the image build date after every reboot or flash. Set it from
the host over USB ADB:

```bash
./scripts/sync-beluga-time.sh --once     # clock from the host, zone from the host
./scripts/sync-beluga-time.sh --once --zone America/Los_Angeles --dry-run
./scripts/sync-beluga-time.sh --install  # user service: sync on every connect
./scripts/sync-beluga-time.sh --uninstall
```

The clock is set in UTC and left alone when it is already within 3 seconds. The
zone goes through timed's `wall_clock_settings` (opcode 256), the same service
the Settings app uses, and is checked by reading `/etc/localtime` back. Use
`--no-zone` to leave the zone alone. Only the serial `231aef53` (or
`$BELUGA_SERIAL`) is touched. `touch ~/.local/state/bolide/time-sync.pause`
pauses syncing, for example during a battery measurement window that must not
step the clock. Run `scripts/tests/test-sync-beluga-time.sh` for the host tests.

## Storage layout

All BolideOS storage lives on the development SSD (ext4 UUID
`3cd2b174-333c-42f3-b4fd-84d09d1e1721`, mounted at `/mnt/development`).
The original paths under `/mnt/code/sources/bolideos` are preserved by
persistent bind mounts in `/etc/fstab` (all `nofail`, requiring
`/mnt/development`), so Copilot sessions, `EXTERNALSRC` paths and the
container's `-v "$source_dir:$source_dir"` mount keep working unchanged.

| Path (original, still valid) | Real location |
| --- | --- |
| `/mnt/code/sources/bolideos` (all repos, `.scratch`) | `/mnt/development/sources/bolideos` |
| `asteroid/build/tmp` | `/mnt/development/builds/bolideos/asteroid-tmp` |
| `asteroid/build/downloads` (`DL_DIR`) | `/mnt/development/cache/bolideos/downloads` |
| `asteroid/build/sstate-cache` (`SSTATE_DIR`) | `/mnt/development/cache/bolideos/sstate-cache` |
| `asteroid/build/cache` | `/mnt/development/cache/bolideos/asteroid-cache` |

Gradle (`~/.gradle`) and ccache use the shared `/mnt/development/cache/`
bind mounts. The `localhost/bolideos-build` Podman image stays in the user's
Podman storage. Do not use `git clean` in `asteroid/` (mount points).

Stay tuned about the project on [Matrix](https://matrix.to/#/#Asteroid:matrix.org) and [Twitter](http://twitter.com/AsteroidOS).

Report any problem on [the project's issues tracker](https://github.com/AsteroidOS/asteroid/issues).
