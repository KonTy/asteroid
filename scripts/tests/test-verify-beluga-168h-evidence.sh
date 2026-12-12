#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(cd -- "$script_dir/.." && pwd)"
runner="$scripts_dir/verify-beluga-168h-evidence.sh"
tmpdir="$script_dir/.test-beluga-168h.$$"
serial=231aef53
candidate_id=integrated-candidate
run_id=beluga-168h-fixture
boot_id=00000000-0000-4000-8000-000000000123
started_ms=1760000000000
ended_ms=1760604800000
duration_seconds=604800

cleanup() {
    if [[ -d "$tmpdir" && "${BELUGA_168H_KEEP_TEST_TMP:-0}" != "1" ]]; then
        rm -rf -- "$tmpdir"
    fi
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

expect_failure() {
    local description=$1
    shift
    if "$@" >"$tmpdir/failure.out" 2>"$tmpdir/failure.err"; then
        fail "$description unexpectedly succeeded"
    fi
}

hash_file() {
    sha256sum "$1" | awk '{print $1}'
}

size_file() {
    stat -Lc '%s' "$1"
}

write_audit() {
    local directory=$1 label=$2 captured_ms=$3 uptime=$4 ticks=$5 \
        suspend_success=$6 misses=$7 duplicates=$8 steps=$9 battery_level=${10}
    local lease_expiry=$((captured_ms + 600000))
    mkdir -m 700 "$directory"
    cat >"$directory/00-read-plan.txt" <<EOF
READ-ONLY FINAL SERVICE AUDIT (expected boot $boot_id):
No write-capable service, display, radio, sysfs, lifecycle or database command
is present in this plan.

Evidence identity:
  plan_format=beluga-final-services-v1
  serial=$serial
  candidate_id=$candidate_id
  run_id=$run_id
  expected_boot_id=$boot_id
EOF

    {
        printf 'metric\tboot_id\t%s\n' "$boot_id"
        printf 'metric\tcaptured_epoch_ms\t%s\n' "$captured_ms"
        printf 'metric\tuptime_seconds\t%s\n' "$uptime"
        printf 'metric\tproduct\tbeluga\n'
        printf 'metric\tserial\t%s\n' "$serial"
        printf 'metric\thw_id\t10\n'
        printf 'metric\tautosleep\tmem\n'
        printf 'metric\tosrelease\t4.9.112\n'
        printf 'metric\tlifecycle_desired\toff\n'
        printf 'metric\tlifecycle_applied\toff\n'
        printf 'metric\tlifecycle_mode\tweek\n'
        printf 'metric\tlifecycle_reason\tweek-idle-applied\n'
        printf 'metric\tuser_linger\tyes\n'
        printf 'metric\tuser_unit_state\tactive\n'
        printf 'metric\tuser_shell_state\ts "active"\n'
        printf 'metric\tcompositor_owner\ttrue\n'
        printf 'metric\tcompositor_interface\ttrue\n'
        printf 'metric\trmt_storage\tstopped\n'
        printf 'metric\tpath_after_count\t0\n'
        printf 'metric\tpolicy_after\tdbus.service systemd-logind.service bolide-powerd.service\n'
        printf 'metric\tpowerd_after\tdbus.service\n'
        printf 'metric\taudio_module_count\t0\n'
        printf 'metric\taudio_loader_count\t0\n'
        printf 'metric\twlan_module_count\t0\n'
        printf 'metric\tapr_driver_count\t2\n'
        printf 'metric\tadsp_loader_control\t0\n'
        printf 'metric\twcnss_state\tOFFLINE\n'
        printf 'metric\tmodem_state\tOFFLINE\n'
        printf 'metric\ttouch_device\t/sys/devices/platform/soc/test/3-0024\n'
        printf 'metric\ttouch_driver\tcyttsp5_i2c_adapter\n'
        printf 'metric\ttouch_easy\t0\n'
        printf 'metric\ttouch_gesture\t0x01\n'
        printf 'metric\ttouch_sleep\toff\n'
        printf 'metric\twake_lock_count\t0\n'
        printf 'metric\twake_locks\t\n'
        printf 'metric\tmce_mux_present\t0\n'
        printf 'metric\tcpu_online\t0\n'
        printf 'metric\tcpu0_governor\tschedutil\n'
        printf 'metric\tonline_cpu_count\t1\n'
        printf 'metric\tsuspend_success\t%s\n' "$suspend_success"
        printf 'metric\tsuspend_fail\t0\n'
        printf 'metric\tsuspend_failed_freeze\t0\n'
        printf 'metric\tsuspend_failed_prepare\t0\n'
        printf 'metric\tsuspend_failed_suspend\t0\n'
        printf 'metric\tsuspend_failed_resume\t0\n'
        printf 'metric\trpm_apss_xo_ticks\t%s\n' "$ticks"

        emit_unit() {
            local unit=$1 active=$2 sub=$3 file_state=${4:-enabled}
            printf 'unit\t%s\tLoadState\tloaded\n' "$unit"
            printf 'unit\t%s\tUnitFileState\t%s\n' "$unit" "$file_state"
            printf 'unit\t%s\tActiveState\t%s\n' "$unit" "$active"
            printf 'unit\t%s\tSubState\t%s\n' "$unit" "$sub"
            printf 'unit\t%s\tFragmentPath\t/usr/lib/systemd/system/%s\n' \
                "$unit" "$unit"
            printf 'unit\t%s\tAfter\t\n' "$unit"
        }
        for unit in \
            dsme.service android-init.service usb-moded.service \
            android-tools-adbd.service bolide-powerd.service \
            suspend-helper.service bolide-user-lifecycle-init.service \
            bolide-user-warm.service; do
            emit_unit "$unit" active running
        done
        printf 'unit\tmce.service\tLoadState\tmasked\n'
        printf 'unit\tmce.service\tUnitFileState\tmasked\n'
        printf 'unit\tmce.service\tActiveState\tinactive\n'
        printf 'unit\tmce.service\tSubState\tdead\n'
        printf 'unit\tmce.service\tFragmentPath\t/etc/systemd/system/mce.service\n'
        printf 'unit\tmce.service\tAfter\t\n'
        emit_unit bolide-user-policy.path active waiting
        emit_unit user@1000.service active running
        emit_unit bolide-user-policy.service inactive dead
        emit_unit bolide-user-restore.service inactive dead
        for unit in \
            bolide-subsystem@wifi.service bolide-hardware@wifi.service \
            bolide-subsystem@audio.service bolide-hardware@audio.service \
            bolide-subsystem@modem.service bolide-hardware@modem.service \
            bolide-subsystem@touch.service bolide-hardware@touch.service; do
            emit_unit "$unit" inactive dead disabled
        done
        emit_state() {
            local name=$1 state=$2 reason=$3
            printf 'state\t%s\tstate\t%s\n' "$name" "$state"
            printf 'state\t%s\treason\t%s\n' "$name" "$reason"
        }
        emit_state wifi inactive consumers-stopped-hardware-stopped
        emit_state hardware-wifi inactive \
            wcnss-pil-offline-collapse-verified
        emit_state audio inactive consumers-stopped-hardware-stopped
        emit_state hardware-audio inactive \
            adsp-pil-offline-collapse-verified
        emit_state modem inactive consumers-stopped-hardware-stopped
        emit_state hardware-modem inactive \
            modem-pil-offline-collapse-verified
        emit_state touch inactive consumers-stopped-hardware-stopped
        emit_state hardware-touch inactive stopped
        emit_state suspend active autosleep-native-powerd-compositor-ready
    } >"$directory/10-runtime.tsv"

    jq -n \
        --argjson misses "$misses" \
        --argjson duplicates "$duplicates" \
        --argjson steps "$steps" \
        --argjson expiry "$lease_expiry" \
        --argjson battery_level "$battery_level" \
        '{
          active_profile:"week",
          battery:{
            level:$battery_level,
            charging:false,
            charger_connected:true,
            hardware_revision:"A",
            design_capacity_mah:300,
            capacity_source:"beluga_hardware_revision"
          },
          display:{
            state_status:"applied", display_on:false,
            display:{on:false,state:"off"}
          },
          workout:{active:false,paused:false},
          health:{
            running:true, workout_active:false,
            hr_sampling_mode:"ten_minute_burst",
            hr_burst_active:false,
            hr_cadence_seconds:600,
            hr_wake_alarm_armed:true,
            hr_wake_alarm_fault:"",
            step_recovery_cadence_seconds:600,
            step_recovery_coalesced:true,
            hr_misses:$misses,
            hr_duplicates_rejected:$duplicates,
            last_step_counter:$steps,
            step_source:"stepcountersensor"
          },
          sensors:{
            backend:"sensorfw", backend_ready:true,
            pending_sensor_states:[],
            leases:[{
              lease_id:"daily-step", sensor:"step_count",
              caller:"bolide-powerd-health",
              purpose:"daily-hardware-step-counter",
              interval_ms:600000, ttl_ms:900000,
              acquired_at_ms:($expiry-900000), expires_at_ms:$expiry
            }]
          },
          subsystems:{
            initialized:true, transitioning:false,
            sensor_startup_reset_complete:true,
            retry_pending:false, async_retry_pending:false,
            async_attempts:0, last_error:"",
            states:{
              wifi:{
                state:"inactive",
                reason:"consumers-stopped-hardware-stopped",
                hardware_state:"inactive",
                hardware_reason:"wcnss-pil-offline-collapse-verified"
              },
              audio:{
                state:"inactive",
                reason:"consumers-stopped-hardware-stopped",
                hardware_state:"inactive",
                hardware_reason:"adsp-pil-offline-collapse-verified"
              },
              modem:{
                state:"inactive",
                reason:"consumers-stopped-hardware-stopped",
                hardware_state:"inactive",
                hardware_reason:"modem-pil-offline-collapse-verified"
              },
              touch:{
                state:"inactive", reason:"consumers-stopped-hardware-stopped",
                hardware_state:"inactive", hardware_reason:"stopped"
              },
              sensors:{state:"active",hardware_state:"active"}
            }
          },
          user_lifecycle:{
            started:true, startup_reconstruction_pending:false,
            system_wake_pending:false, warmup_pending:false,
            mce_retry_scheduled:false, mode:"week",
            desired:"off", applied:"off", stop_lock_present:false
          }
        }' >"$directory/11-powerd-state.json"

    cat >"$directory/12-mce-display.txt" <<'EOF'
owner
method return
   string ":1.77"
powerd-owner
method return
   string ":1.77"
display
method return
   string "off"
EOF
    cat >"$directory/assertions.txt" <<'EOF'
PASS boot_id exact
PASS required units loaded/active and optional units not active
PASS WCNSS/audio/modem terminal truth matches raw PIL state
PASS touch inactive with exact cyttsp driver/gesture
PASS suspend active and autosleep mem
PASS MCE unit is masked while the compatibility name is powerd-owned and off
PASS on-watch battery percentage is available and charging is false
PASS lifecycle Week display/input off with warm user residency and path ordering
PASS audio modules=0, wlan modules=0, loader=0-or-missing
PASS one online CPU0 using schedutil
PASS powerd subsystem reconciliation settled without retries
EOF
    chmod 0600 "$directory"/*
    seal_audit "$directory"
}

seal_audit() {
    local directory=$1
    (
        cd "$directory"
        sha256sum -- 00-read-plan.txt 10-runtime.tsv 11-powerd-state.json \
            12-mce-display.txt assertions.txt >SHA256SUMS
    )
    chmod 0600 "$directory/SHA256SUMS"
}

write_meter_certificate() {
    local file=$1
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --arg run "$run_id" \
        --argjson start "$started_ms" \
        --argjson end "$ended_ms" '
        {
          schema_version:1, product:"beluga",
          serial:$serial, candidate_id:$candidate, run_id:$run,
          asset_id:"meter-01",
          manufacturer:"Fixture Instruments",
          model:"calibrated-smu",
          meter_serial_number:"SMU-001",
          certificate_id:"CAL-001",
          valid_from_unix_ms:($start-31536000000),
          valid_until_unix_ms:($end+31536000000),
          laboratory:"Independent Fixture Metrology"
        }' >"$file"
    chmod 0600 "$file"
    (
        cd "$(dirname "$file")"
        sha256sum "$(basename "$file")" >"$(basename "$file").sha256"
    )
    chmod 0600 "$file.sha256"
}

write_meter() {
    local file=$1 current=${2:-1.50}
    local certificate_hash
    certificate_hash="$(hash_file "$(dirname "$file")/meter-calibration.json")"
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --arg run "$run_id" \
        --arg boot "$boot_id" \
        --argjson start "$started_ms" \
        --argjson end "$ended_ms" \
        --argjson duration "$duration_seconds" \
        --argjson current "$current" \
        --arg certificate_hash "$certificate_hash" \
        '{
          schema_version:1, product:"beluga", hw_id:10,
          serial:$serial, candidate_id:$candidate, run_id:$run,
          boot_id:$boot, started_unix_ms:$start, ended_unix_ms:$end,
          duration_seconds:$duration,
          source:"external-meter", unit:"mA",
          meter:{
            asset_id:"meter-01", manufacturer:"Fixture Instruments",
            model:"calibrated-smu", serial_number:"SMU-001",
            firmware:"1.2.3",
            calibration_certificate_id:"CAL-001",
            calibration_certificate_sha256:$certificate_hash,
            calibration_valid_from_unix_ms:($start-31536000000),
            calibration_valid_until_unix_ms:($end+31536000000)
          },
          sampling:{max_gap_seconds:300},
          average_discharge_ma:$current,
          samples:[range(0;2017) | {
            sequence:(.+1), unix_ms:($start+(. * 300000)),
            current_ma:$current
          }]
        }' >"$file"
    chmod 0600 "$file"
}

write_battery_checkpoints() {
    local file=$1
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --arg run "$run_id" \
        --arg boot "$boot_id" \
        --argjson start "$started_ms" \
        --argjson end "$ended_ms" \
        --argjson duration "$duration_seconds" \
        '{
          schema_version:1, product:"beluga", hw_id:10,
          serial:$serial, candidate_id:$candidate, run_id:$run,
          boot_id:$boot, started_unix_ms:$start, ended_unix_ms:$end,
          duration_seconds:$duration,
          source:"on-watch-battery-checkpoints",
          unit:"percent",
          measurement_kind:"observed-endurance",
          calibrated_current_or_energy:false,
          checkpoints:[
            {
              sequence:1, unix_ms:($start+86400000),
              battery_percent:81, capture_method:"manual-watch-display"
            },
            {
              sequence:2, unix_ms:($start+259200000),
              battery_percent:65, capture_method:"manual-watch-display"
            },
            {
              sequence:3, unix_ms:($start+432000000),
              battery_percent:49, capture_method:"manual-watch-display"
            }
          ]
        }' >"$file"
    chmod 0600 "$file"
}

write_watchdog() {
    local file=$1
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --arg run "$run_id" \
        --arg boot "$boot_id" \
        --argjson start "$started_ms" \
        --argjson end "$ended_ms" \
        --argjson duration "$duration_seconds" \
        '{
          schema_version:1, product:"beluga", hw_id:10,
          serial:$serial, candidate_id:$candidate, run_id:$run,
          boot_id:$boot, started_unix_ms:$start, ended_unix_ms:$end,
          duration_seconds:$duration,
          source:"external-independent-watchdog",
          watchdog_id:"watchdog-physical-01",
          attestation:{
            independent_from_adb:true, adb_disconnected:true,
            charger_disconnected:true, charging_event_count:0,
            adb_poll_attempts:0, network_poll_attempts:0
          },
          recovery:{
            independent_from_adb:true, ready:true,
            path_id:"physical-button-plus-power-cycle",
            events:[], event_count:0
          },
          residency:{resident_seconds:592704, expected_seconds:$duration},
          heartbeats:[range(0;2017) | {
            sequence:(.+1), unix_ms:($start+(. * 300000))
          }]
        }' >"$file"
    chmod 0600 "$file"
}

write_hr() {
    local file=$1
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --arg run "$run_id" \
        --arg boot "$boot_id" \
        --argjson start "$started_ms" \
        --argjson end "$ended_ms" \
        --argjson duration "$duration_seconds" \
        '{
          schema_version:1, product:"beluga", hw_id:10,
          serial:$serial, candidate_id:$candidate, run_id:$run,
          boot_id:$boot, started_unix_ms:$start, ended_unix_ms:$end,
          duration_seconds:$duration,
          source:"sensorfw", cadence_seconds:600,
          samples:[range(0;970) | . as $window | {
            sample_id:("hr-"+($window|tostring)),
            window_index:$window,
            unix_ms:($start + ($window*600000) + 30000),
            source_ts_ms:($start + ($window*600000) + 30100),
            value_bpm:(60 + ($window % 20)), quality:0
          }],
          misses:[range(970;1008) | . as $window | {
            window_index:$window,
            unix_ms:($start + ($window*600000) + 45000),
            reason:"no_contact"
          }],
          duplicates_rejected:[range(0;2) | . as $window | {
            event_id:("duplicate-"+($window|tostring)),
            window_index:$window,
            source_ts_ms:($start + ($window*600000) + 30100)
          }],
          summary:{
            expected_windows:1008, valid_count:970, miss_count:38,
            duplicates_rejected_count:2, attempt_count:1010
          }
        }' >"$file"
    chmod 0600 "$file"
}

write_step_reboots() {
    local file=$1
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --argjson start "$started_ms" '
        {
          schema_version:1, product:"beluga", hw_id:10,
          serial:$serial, candidate_id:$candidate,
          qualification_id:"step-reboot-qualification",
          source:"powerd-boundary",
          events:[
            {
              sequence:1,
              before_boot_id:"00000000-0000-4000-8000-000000000101",
              after_boot_id:"00000000-0000-4000-8000-000000000102",
              before_step_count:100000,
              after_step_count:100000,
              before_unix_ms:($start-7200000),
              after_unix_ms:($start-7130000),
              before_service_sha256:
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              after_service_sha256:
                "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
              service_truth:"pass",
              display_off:true,
              step_source:"stepcountersensor"
            },
            {
              sequence:2,
              before_boot_id:"00000000-0000-4000-8000-000000000102",
              after_boot_id:"00000000-0000-4000-8000-000000000123",
              before_step_count:100000,
              after_step_count:100010,
              before_unix_ms:($start-3600000),
              after_unix_ms:($start-3530000),
              before_service_sha256:
                "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
              after_service_sha256:
                "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
              service_truth:"pass",
              display_off:true,
              step_source:"sensorfw"
            }
          ]
        }' >"$file"
    chmod 0600 "$file"
    (
        cd "$(dirname "$file")"
        sha256sum "$(basename "$file")" >"$(basename "$file").sha256"
    )
    chmod 0600 "$file.sha256"
}

write_hike_database() {
    local file=$1
    python3 - "$file" "$started_ms" <<'PY'
import json
import sqlite3
import sys

path, started = sys.argv[1], int(sys.argv[2])
session = "hike-powerd-persisted"
closed = started + 3600000
first = started + 3660000
last = started + 7200000
state = {
    "active": False,
    "paused": False,
    "status": "completed",
    "recoverable": False,
    "session_id": session,
    "workout_type": "hike",
    "profile_id": "hike_balanced",
    "previous_profile_id": "week",
    "start_timestamp_ms": started + 3500000,
    "end_timestamp_ms": last + 1000,
    "last_heartbeat": last,
    "source": "powerd",
    "persistence_authoritative": True,
    "metrics": {
        "steps": 100,
        "heart_rate": 72,
        "latitude": 37.4419,
        "longitude": -122.143,
        "pressure_pa": 89950,
    },
}
connection = sqlite3.connect(path)
try:
    connection.executescript("""
        CREATE TABLE workout_state (
          session_id TEXT PRIMARY KEY,
          active INTEGER NOT NULL,
          paused INTEGER NOT NULL,
          status TEXT NOT NULL,
          workout_type TEXT NOT NULL,
          profile_id TEXT NOT NULL,
          previous_profile_id TEXT,
          start_ts INTEGER NOT NULL,
          last_heartbeat INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          state_json TEXT NOT NULL
        );
        CREATE TABLE health_samples (
          ts INTEGER NOT NULL,
          metric TEXT NOT NULL,
          value REAL NOT NULL,
          quality INTEGER DEFAULT 0,
          source TEXT NOT NULL DEFAULT 'unknown',
          source_ts INTEGER NOT NULL DEFAULT 0,
          metadata TEXT,
          workout_session_id TEXT
        );
    """)
    connection.execute(
        "INSERT INTO workout_state VALUES (?,?,?,?,?,?,?,?,?,?,?)",
        (session, 0, 0, "completed", "hike", "hike_balanced", "week",
         state["start_timestamp_ms"], last, last + 1000,
         json.dumps(state, sort_keys=True,
                    separators=(",", ":"), ensure_ascii=True)))
    samples = [
        (first, "workout_steps", 10, 0, "sensorfw", first,
         {"sequence": 10, "absolute_counter": 100010}, session),
        (first + 1000, "hr", 72, 0, "sensorfw", first + 1000,
         {"sequence": 50, "workout_type": "hike"}, session),
        (first + 2000, "gps", 25, 0, "geoclue2", first + 2000,
         {"sequence": 100, "latitude": 37.4419, "longitude": -122.143,
          "altitude_m": 22.5, "accuracy_m": 12.0,
          "workout_type": "hike"}, session),
        (last, "barometer", 89950, 0, "sensorfw", 1234567,
         {"sequence": 250, "pressure_pa": 89950,
          "workout_type": "hike",
          "timestamp_origin": "sensorfw_monotonic"}, session),
    ]
    connection.executemany(
        "INSERT INTO health_samples "
        "(ts,metric,value,quality,source,source_ts,metadata,"
        " workout_session_id) VALUES (?,?,?,?,?,?,?,?)",
        [(ts, metric, value, quality, source, source_ts,
          json.dumps(metadata, sort_keys=True,
                     separators=(",", ":"), ensure_ascii=True),
          workout_id)
         for ts, metric, value, quality, source, source_ts,
             metadata, workout_id in samples])
    connection.commit()
finally:
    connection.close()
PY
}

hike_payload_hash() {
    local file=$1
    python3 - "$file" <<'PY'
import hashlib
import json
import sqlite3
import sys

session = "hike-powerd-persisted"
connection = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro&immutable=1",
                            uri=True)
try:
    state_text = connection.execute(
        "SELECT state_json FROM workout_state WHERE session_id=?",
        (session,)).fetchone()[0]
    rows = connection.execute(
        "SELECT ts, metric, value, quality, source, source_ts, metadata "
        "FROM health_samples WHERE workout_session_id=? "
        "AND metric IN ('hr','workout_steps','gps','barometer') "
        "ORDER BY ts,rowid", (session,)).fetchall()
finally:
    connection.close()
samples = [{
    "metric": metric,
    "metadata": json.loads(metadata or "{}"),
    "quality": quality,
    "source": source,
    "source_ts": source_ts,
    "ts": ts,
    "value": value,
} for ts, metric, value, quality, source, source_ts, metadata in rows]
payload = {
    "samples": samples,
    "session_id": session,
    "workout": json.loads(state_text),
}
print(hashlib.sha256(json.dumps(
    payload, sort_keys=True, separators=(",", ":"),
    ensure_ascii=True).encode("utf-8")).hexdigest())
PY
}

write_manual_ini() {
    local file=$1 hike_hash=$2
    cat >"$file" <<EOF
schema_version=1
product=beluga
hw_id=10
serial=$serial
candidate_id=$candidate_id
run_id=$run_id
boot_id=$boot_id
started_unix_ms=$started_ms
ended_unix_ms=$ended_ms
duration_seconds=$duration_seconds
source=powerd
hike_ui_closed=pass
recording_continued=pass
hike_persisted=pass
hike_session_id=hike-powerd-persisted
hike_ui_closed_unix_ms=$((started_ms + 3600000))
hike_first_heartbeat_unix_ms=$((started_ms + 3660000))
hike_last_heartbeat_unix_ms=$((started_ms + 7200000))
hike_first_sample_sequence=10
hike_last_sample_sequence=250
hike_persisted_sha256=$hike_hash
button_wake=pass
charger_restore=pass
alarm_wake=pass
mce_recovery=pass
EOF
    chmod 0600 "$file"
}

write_manual_json() {
    local file=$1 hike_hash=$2
    jq -n \
        --arg serial "$serial" \
        --arg candidate "$candidate_id" \
        --arg run "$run_id" \
        --arg boot "$boot_id" \
        --arg hike_hash "$hike_hash" \
        --argjson start "$started_ms" \
        --argjson end "$ended_ms" \
        --argjson duration "$duration_seconds" \
        '{
          schema_version:1, product:"beluga", hw_id:10,
          serial:$serial, candidate_id:$candidate, run_id:$run,
          boot_id:$boot, started_unix_ms:$start, ended_unix_ms:$end,
          duration_seconds:$duration, source:"powerd",
          hike_ui_closed:"pass", recording_continued:"pass",
          hike_persisted:"pass", hike_session_id:"hike-powerd-persisted",
          hike_ui_closed_unix_ms:($start+3600000),
          hike_first_heartbeat_unix_ms:($start+3660000),
          hike_last_heartbeat_unix_ms:($start+7200000),
          hike_first_sample_sequence:10,
          hike_last_sample_sequence:250,
          hike_persisted_sha256:$hike_hash,
          button_wake:"pass", charger_restore:"pass", alarm_wake:"pass",
          mce_recovery:"pass"
        }' >"$file"
    chmod 0600 "$file"
}

seal_identity() {
    local case_dir=$1 include_meter=${2:-0}
    (
        cd "$case_dir"
        jq -n \
            --arg serial "$serial" \
            --arg candidate "$candidate_id" \
            --arg run "$run_id" \
            --arg boot "$boot_id" \
            --argjson start "$started_ms" \
            --argjson end "$ended_ms" \
            --argjson duration "$duration_seconds" \
            --arg rootfs_hash "$(hash_file rootfs.ext4)" \
            --argjson rootfs_size "$(size_file rootfs.ext4)" \
            --arg boot_hash "$(hash_file boot.fastboot)" \
            --argjson boot_size "$(size_file boot.fastboot)" \
            --arg manifest_hash "$(hash_file image.manifest)" \
            --argjson manifest_size "$(size_file image.manifest)" \
            --arg kernel_hash "$(hash_file kernel.config)" \
            --argjson kernel_size "$(size_file kernel.config)" \
            --arg revisions_hash "$(hash_file source-revisions.tsv)" \
            --argjson revisions_size "$(size_file source-revisions.tsv)" \
            --arg fence_hash "$(hash_file source-fence.tsv)" \
            --argjson fence_size "$(size_file source-fence.tsv)" \
            --arg start_final "$(hash_file start/SHA256SUMS)" \
            --arg end_final "$(hash_file end/SHA256SUMS)" \
            --arg battery_checkpoints \
                "$(hash_file battery-checkpoints.json)" \
            --arg meter "$(hash_file meter.json)" \
            --arg calibration "$(hash_file meter-calibration.json)" \
            --arg watchdog "$(hash_file watchdog.json)" \
            --arg hr "$(hash_file hr.json)" \
            --arg step_reboot "$(hash_file step-reboot.json)" \
            --arg manual "$(hash_file manual-evidence.ini)" \
            --arg start_archive "$(hash_file start-data.tar)" \
            --arg start_archive_sidecar \
                "$(hash_file start-data.tar.sha256)" \
            --arg end_archive "$(hash_file end-data.tar)" \
            --arg end_archive_sidecar \
            "$(hash_file end-data.tar.sha256)" \
            --argjson include_meter "$include_meter" \
            '{
              schema_version:1, product:"beluga", hw_id:10,
              serial:$serial, candidate_id:$candidate, run_id:$run,
              boot_id:$boot, started_unix_ms:$start, ended_unix_ms:$end,
              duration_seconds:$duration,
              artifacts:{
                rootfs:{sha256:$rootfs_hash,size_bytes:$rootfs_size},
                boot:{sha256:$boot_hash,size_bytes:$boot_size},
                image_manifest:{
                  sha256:$manifest_hash,size_bytes:$manifest_size},
                kernel_config:{
                  sha256:$kernel_hash,size_bytes:$kernel_size},
                source_revisions:{
                  sha256:$revisions_hash,size_bytes:$revisions_size},
                source_fence:{sha256:$fence_hash,size_bytes:$fence_size}
              },
              evidence:({
                start_final_sha256sum_manifest:$start_final,
                end_final_sha256sum_manifest:$end_final,
                battery_checkpoints_json:$battery_checkpoints,
                watchdog_json:$watchdog,
                hr_json:$hr, step_reboot_json:$step_reboot,
                manual_evidence:$manual,
                start_data_archive:$start_archive,
                start_data_archive_sidecar:$start_archive_sidecar,
                end_data_archive:$end_archive,
                end_data_archive_sidecar:$end_archive_sidecar
              } + (if $include_meter then {
                meter_json:$meter,
                meter_calibration:$calibration
              } else {} end))
            }' >source-identity.json
        chmod 0600 source-identity.json
        sha256sum source-identity.json >source-identity.json.sha256
        chmod 0600 source-identity.json.sha256
    )
}

create_valid_case() {
    local case_dir=$1 start_ticks end_ticks
    mkdir -p -m 700 "$case_dir"
    printf 'rootfs fixture\n' >"$case_dir/rootfs.ext4"
    printf 'boot fixture\n' >"$case_dir/boot.fastboot"
    printf 'image manifest fixture\n' >"$case_dir/image.manifest"
    printf 'kernel config fixture\n' >"$case_dir/kernel.config"
    chmod 0600 "$case_dir"/*

    cat >"$case_dir/source-revisions.tsv" <<'EOF'
path	commit	remote
asteroid	74b5ba03d02ceecec3b183279800b1bb51514ed4	https://example.invalid/asteroid.git
bolide-powerd	340cf27d77ae161e702d6ebe14e3c5077b4b22a0	https://example.invalid/powerd.git
EOF
    revision_hash="$(hash_file "$case_dir/source-revisions.tsv")"
    {
        printf 'metadata\tBATTERY_PLAN.md\tfile\t644\t%s\t-\n' \
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        printf 'metadata\tasteroid/build/conf/bblayers.conf\tfile\t644\t%s\t-\n' \
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        printf 'metadata\tasteroid/build/conf/local.conf\tfile\t644\t%s\t-\n' \
            "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
        printf 'metadata\tsource-revisions.tsv\tfile\t600\t%s\t-\n' \
            "$revision_hash"
        for path in \
            bolide-powerd/src/subsystemcontroller.cpp \
            bolide-powerd/src/sensorfwbackend.cpp \
            bolide-powerd/src/workoutcontroller.cpp \
            meta-bolide/recipes-core/image/asteroid-image.bbappend \
            asteroid/scripts/assert-beluga-final-services.sh \
            asteroid/scripts/verify-beluga-168h-evidence.sh; do
            printf 'source\t%s\tfile\t644\t%s\t-\n' "$path" \
                "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        done
    } >"$case_dir/source-fence.tsv"
    (
        cd "$case_dir"
        sha256sum source-fence.tsv >source-fence.tsv.sha256
    )
    chmod 0600 "$case_dir/source-revisions.tsv" \
        "$case_dir/source-fence.tsv" "$case_dir/source-fence.tsv.sha256"

    start_ticks=0
    end_ticks="$(
        awk 'BEGIN { printf "%.0f", 604820 * 0.98 * 19200000 }'
    )"
    write_audit "$case_dir/start" start $((started_ms - 10000)) \
        1000 "$start_ticks" 100 5 7 100000 94
    write_audit "$case_dir/end" end $((ended_ms + 10000)) \
        605820 "$end_ticks" 1100 43 9 130000 37
    write_meter_certificate "$case_dir/meter-calibration.json"
    write_meter "$case_dir/meter.json"
    write_battery_checkpoints "$case_dir/battery-checkpoints.json"
    write_watchdog "$case_dir/watchdog.json"
    write_hr "$case_dir/hr.json"
    write_step_reboots "$case_dir/step-reboot.json"
    start_service_hash="$(hash_file "$case_dir/start/SHA256SUMS")"
    jq --arg hash "$start_service_hash" '
        .events[0].after_service_sha256=$hash |
        .events[1].before_service_sha256=$hash |
        .events[1].after_service_sha256=$hash' \
        "$case_dir/step-reboot.json" >"$case_dir/step-reboot.new"
    mv "$case_dir/step-reboot.new" "$case_dir/step-reboot.json"
    (
        cd "$case_dir"
        sha256sum step-reboot.json >step-reboot.json.sha256
    )

    mkdir -p "$case_dir/export/home/ceres/.config/bolide-powerd"
    write_hike_database \
        "$case_dir/export/home/ceres/.config/bolide-powerd/health.db"
    chmod 0600 \
        "$case_dir/export/home/ceres/.config/bolide-powerd/health.db"
    hike_hash="$(
        hike_payload_hash \
            "$case_dir/export/home/ceres/.config/bolide-powerd/health.db"
    )"
    write_manual_ini "$case_dir/manual-evidence.ini" "$hike_hash"
    for boundary in start end; do
        "$scripts_dir/create-beluga-data-archive.sh" \
            --source-root "$case_dir/export" \
            --archive "$case_dir/$boundary-data.tar" \
            --serial "$serial" >/dev/null
    done

    seal_identity "$case_dir"
}

run_verifier() {
    local case_dir=$1
    local -a checkpoint_args=()
    shift
    if [[ "${BELUGA_168H_WITHOUT_CHECKPOINTS:-0}" != "1" ]]; then
        checkpoint_args=(
            --battery-checkpoints-json
            "$case_dir/battery-checkpoints.json"
        )
    fi
    "$runner" \
        --serial "$serial" \
        --candidate-id "$candidate_id" \
        --run-id "$run_id" \
        --expected-boot-id "$boot_id" \
        --start-final "$case_dir/start" \
        --end-final "$case_dir/end" \
        "${checkpoint_args[@]}" \
        --watchdog-json "$case_dir/watchdog.json" \
        --hr-json "$case_dir/hr.json" \
        --step-reboot-json "$case_dir/step-reboot.json" \
        --manual-evidence "$case_dir/manual-evidence.ini" \
        --start-data-archive "$case_dir/start-data.tar" \
        --end-data-archive "$case_dir/end-data.tar" \
        --rootfs "$case_dir/rootfs.ext4" \
        --boot "$case_dir/boot.fastboot" \
        --image-manifest "$case_dir/image.manifest" \
        --kernel-config "$case_dir/kernel.config" \
        --source-revisions "$case_dir/source-revisions.tsv" \
        --source-fence "$case_dir/source-fence.tsv" \
        --source-identity "$case_dir/source-identity.json" \
        "$@"
}

clone_case() {
    local name=$1
    cp -a "$tmpdir/valid" "$tmpdir/$name"
}

bash -n "$runner"
[[ -x "$runner" ]] || fail "168-hour verifier is not executable"

mkdir -m 700 "$tmpdir"
create_valid_case "$tmpdir/valid"

printf '== host-only 168-hour dry plan ==\n'
dry_output="$tmpdir/dry-run.txt"
ADB_BIN="$tmpdir/adb-must-not-run" \
    run_verifier "$tmpdir/valid" --dry-run >"$dry_output"
grep -Fq 'HOST-ONLY 168-HOUR EVIDENCE PLAN' "$dry_output" ||
    fail "dry-run omitted the host-only plan"
grep -Fq 'No ADB, fastboot, device' "$dry_output" ||
    fail "dry-run omitted the no-device fence"
[[ ! -e "$tmpdir/adb-must-not-run" ]] ||
    fail "dry-run invoked ADB"
expect_failure "ADB option accepted" \
    "$runner" --adb-serial 231aef53

printf '== valid 168-hour fixture (INI manual evidence) ==\n'
run_verifier "$tmpdir/valid" >"$tmpdir/valid.out"
grep -Fq 'PASS 168-hour Beluga evidence:' "$tmpdir/valid.out" ||
    fail "valid evidence did not pass"
grep -Fq 'evidence_kind=observed-on-watch-endurance-not-calibrated-current' \
    "$tmpdir/valid.out" ||
    fail "observed endurance was not labeled honestly"
grep -Fq 'optional_computed_discharge_ma=not-provided' \
    "$tmpdir/valid.out" ||
    fail "meter-free primary proof still required calibrated current"

BELUGA_168H_WITHOUT_CHECKPOINTS=1 \
    run_verifier "$tmpdir/valid" >/dev/null ||
    fail "boundary-only battery evidence unexpectedly failed"

clone_case optional-meter
seal_identity "$tmpdir/optional-meter" 1
run_verifier "$tmpdir/optional-meter" \
    --meter-json "$tmpdir/optional-meter/meter.json" \
    --meter-calibration \
        "$tmpdir/optional-meter/meter-calibration.json" \
    >"$tmpdir/optional-meter.out"
grep -Fq 'optional_computed_discharge_ma=1.500000000' \
    "$tmpdir/optional-meter.out" ||
    fail "optional laboratory meter evidence was not recomputed"

printf '== valid 168-hour fixture (JSON manual evidence) ==\n'
clone_case manual-json
hike_hash="$(
    hike_payload_hash \
        "$tmpdir/manual-json/export/home/ceres/.config/bolide-powerd/health.db"
)"
write_manual_json \
    "$tmpdir/manual-json/manual-evidence.ini" "$hike_hash"
seal_identity "$tmpdir/manual-json"
run_verifier "$tmpdir/manual-json" >/dev/null

printf '== 168-hour fail-closed fixtures ==\n'

clone_case wrong-hardware-revision
jq '.battery.hardware_revision="B"' \
    "$tmpdir/wrong-hardware-revision/end/11-powerd-state.json" \
    >"$tmpdir/wrong-hardware-revision/end/state.new"
mv "$tmpdir/wrong-hardware-revision/end/state.new" \
    "$tmpdir/wrong-hardware-revision/end/11-powerd-state.json"
seal_audit "$tmpdir/wrong-hardware-revision/end"
seal_identity "$tmpdir/wrong-hardware-revision"
expect_failure "wrong battery hardware revision" \
    run_verifier "$tmpdir/wrong-hardware-revision"

clone_case short-duration
jq '.duration_seconds=604799' \
    "$tmpdir/short-duration/source-identity.json" \
    >"$tmpdir/short-duration/source-identity.new"
mv "$tmpdir/short-duration/source-identity.new" \
    "$tmpdir/short-duration/source-identity.json"
(cd "$tmpdir/short-duration" &&
    sha256sum source-identity.json >source-identity.json.sha256)
expect_failure "short source-identity duration" \
    run_verifier "$tmpdir/short-duration"

clone_case forged-final
jq '.subsystems.retry_pending=true' \
    "$tmpdir/forged-final/end/11-powerd-state.json" \
    >"$tmpdir/forged-final/end/state.new"
mv "$tmpdir/forged-final/end/state.new" \
    "$tmpdir/forged-final/end/11-powerd-state.json"
seal_audit "$tmpdir/forged-final/end"
seal_identity "$tmpdir/forged-final"
expect_failure "terminal retry state" \
    run_verifier "$tmpdir/forged-final"

clone_case battery-rebound
jq '.battery.level=96' \
    "$tmpdir/battery-rebound/end/11-powerd-state.json" \
    >"$tmpdir/battery-rebound/end/state.new"
mv "$tmpdir/battery-rebound/end/state.new" \
    "$tmpdir/battery-rebound/end/11-powerd-state.json"
seal_audit "$tmpdir/battery-rebound/end"
seal_identity "$tmpdir/battery-rebound"
expect_failure "battery percentage rebound" \
    run_verifier "$tmpdir/battery-rebound"

clone_case battery-empty
jq '.battery.level=0' \
    "$tmpdir/battery-empty/end/11-powerd-state.json" \
    >"$tmpdir/battery-empty/end/state.new"
mv "$tmpdir/battery-empty/end/state.new" \
    "$tmpdir/battery-empty/end/11-powerd-state.json"
seal_audit "$tmpdir/battery-empty/end"
seal_identity "$tmpdir/battery-empty"
expect_failure "watch ended without battery" \
    run_verifier "$tmpdir/battery-empty"

clone_case checkpoint-rebound
jq '.checkpoints[1].battery_percent=82' \
    "$tmpdir/checkpoint-rebound/battery-checkpoints.json" \
    >"$tmpdir/checkpoint-rebound/checkpoints.new"
mv "$tmpdir/checkpoint-rebound/checkpoints.new" \
    "$tmpdir/checkpoint-rebound/battery-checkpoints.json"
seal_identity "$tmpdir/checkpoint-rebound"
expect_failure "nonmonotonic battery checkpoints" \
    run_verifier "$tmpdir/checkpoint-rebound"

clone_case meter-gap
jq '.samples[1].unix_ms=.samples[0].unix_ms' \
    "$tmpdir/meter-gap/meter.json" >"$tmpdir/meter-gap/meter.new"
mv "$tmpdir/meter-gap/meter.new" "$tmpdir/meter-gap/meter.json"
seal_identity "$tmpdir/meter-gap" 1
expect_failure "nonmonotonic meter sample" \
    run_verifier "$tmpdir/meter-gap" \
        --meter-json "$tmpdir/meter-gap/meter.json" \
        --meter-calibration "$tmpdir/meter-gap/meter-calibration.json"

clone_case meter-certificate
jq '.laboratory="Unbound laboratory"' \
    "$tmpdir/meter-certificate/meter-calibration.json" \
    >"$tmpdir/meter-certificate/calibration.new"
mv "$tmpdir/meter-certificate/calibration.new" \
    "$tmpdir/meter-certificate/meter-calibration.json"
(cd "$tmpdir/meter-certificate" &&
    sha256sum meter-calibration.json >meter-calibration.json.sha256)
seal_identity "$tmpdir/meter-certificate" 1
expect_failure "meter calibration certificate mismatch" \
    run_verifier "$tmpdir/meter-certificate" \
        --meter-json "$tmpdir/meter-certificate/meter.json" \
        --meter-calibration \
            "$tmpdir/meter-certificate/meter-calibration.json"

clone_case meter-current
write_meter "$tmpdir/meter-current/meter.json" 1.80
seal_identity "$tmpdir/meter-current" 1
expect_failure "meter current over 1.79 mA" \
    run_verifier "$tmpdir/meter-current" \
        --meter-json "$tmpdir/meter-current/meter.json" \
        --meter-calibration "$tmpdir/meter-current/meter-calibration.json"

clone_case watchdog-poll
jq '.attestation.adb_poll_attempts=1' \
    "$tmpdir/watchdog-poll/watchdog.json" \
    >"$tmpdir/watchdog-poll/watchdog.new"
mv "$tmpdir/watchdog-poll/watchdog.new" \
    "$tmpdir/watchdog-poll/watchdog.json"
seal_identity "$tmpdir/watchdog-poll"
expect_failure "ADB watchdog polling" \
    run_verifier "$tmpdir/watchdog-poll"

clone_case charger-connected
jq '.attestation.charger_disconnected=false' \
    "$tmpdir/charger-connected/watchdog.json" \
    >"$tmpdir/charger-connected/watchdog.new"
mv "$tmpdir/charger-connected/watchdog.new" \
    "$tmpdir/charger-connected/watchdog.json"
seal_identity "$tmpdir/charger-connected"
expect_failure "watch charged during endurance run" \
    run_verifier "$tmpdir/charger-connected"

clone_case recovery-event
jq '.recovery.event_count=1 |
    .recovery.events=[{"type":"manual-recovery"}]' \
    "$tmpdir/recovery-event/watchdog.json" \
    >"$tmpdir/recovery-event/watchdog.new"
mv "$tmpdir/recovery-event/watchdog.new" \
    "$tmpdir/recovery-event/watchdog.json"
seal_identity "$tmpdir/recovery-event"
expect_failure "independent recovery event" \
    run_verifier "$tmpdir/recovery-event"

clone_case suspend-short
sed -i \
    's#metric	rpm_apss_xo_ticks	.*#metric	rpm_apss_xo_ticks	11130000000000#' \
    "$tmpdir/suspend-short/end/10-runtime.tsv"
seal_audit "$tmpdir/suspend-short/end"
seal_identity "$tmpdir/suspend-short"
expect_failure "suspend residency below 97 percent" \
    run_verifier "$tmpdir/suspend-short"

clone_case runtime-lease
jq '.sensors.leases += [{
      lease_id:"gps-runtime", sensor:"gps",
      caller:"bolide-powerd-workout", purpose:"forged",
      expires_at_ms:1760606000000
    }]' \
    "$tmpdir/runtime-lease/end/11-powerd-state.json" \
    >"$tmpdir/runtime-lease/end/state.new"
mv "$tmpdir/runtime-lease/end/state.new" \
    "$tmpdir/runtime-lease/end/11-powerd-state.json"
seal_audit "$tmpdir/runtime-lease/end"
seal_identity "$tmpdir/runtime-lease"
expect_failure "unexpired runtime lease" \
    run_verifier "$tmpdir/runtime-lease"

clone_case pil-offlining
sed -i \
    -e 's/metric\twcnss_state\tOFFLINE/metric\twcnss_state\tOFFLINING/' \
    -e 's/metric\tmodem_state\tOFFLINE/metric\tmodem_state\tOFFLINING/' \
    "$tmpdir/pil-offlining/end/10-runtime.tsv"
seal_audit "$tmpdir/pil-offlining/end"
seal_identity "$tmpdir/pil-offlining"
expect_failure "PIL still OFFLINING" \
    run_verifier "$tmpdir/pil-offlining"

clone_case hr-rate
jq '
  .samples[200:400] as $removed |
  .samples=(.samples[0:200] + .samples[400:]) |
  .misses += ($removed | map({
      window_index:.window_index,
      unix_ms:.unix_ms,
      reason:"no_contact"
    })) |
  .summary.valid_count=770 |
  .summary.miss_count=238 |
  .summary.attempt_count=1010
' "$tmpdir/hr-rate/hr.json" >"$tmpdir/hr-rate/hr.new"
mv "$tmpdir/hr-rate/hr.new" "$tmpdir/hr-rate/hr.json"
jq '.health.hr_misses=243' \
    "$tmpdir/hr-rate/end/11-powerd-state.json" \
    >"$tmpdir/hr-rate/end/state.new"
mv "$tmpdir/hr-rate/end/state.new" \
    "$tmpdir/hr-rate/end/11-powerd-state.json"
seal_audit "$tmpdir/hr-rate/end"
seal_identity "$tmpdir/hr-rate"
expect_failure "HR valid rate below 90 percent" \
    run_verifier "$tmpdir/hr-rate"

clone_case step-regression
jq '.health.last_step_counter=99999' \
    "$tmpdir/step-regression/end/11-powerd-state.json" \
    >"$tmpdir/step-regression/end/state.new"
mv "$tmpdir/step-regression/end/state.new" \
    "$tmpdir/step-regression/end/11-powerd-state.json"
seal_audit "$tmpdir/step-regression/end"
seal_identity "$tmpdir/step-regression"
expect_failure "step counter regression" \
    run_verifier "$tmpdir/step-regression"

clone_case reboot-step-regression
jq '.events[1].after_step_count=.events[1].before_step_count-1' \
    "$tmpdir/reboot-step-regression/step-reboot.json" \
    >"$tmpdir/reboot-step-regression/step-reboot.new"
mv "$tmpdir/reboot-step-regression/step-reboot.new" \
    "$tmpdir/reboot-step-regression/step-reboot.json"
(cd "$tmpdir/reboot-step-regression" &&
    sha256sum step-reboot.json >step-reboot.json.sha256)
seal_identity "$tmpdir/reboot-step-regression"
expect_failure "step counter regression across reboot" \
    run_verifier "$tmpdir/reboot-step-regression"

clone_case manual-mce
sed -i 's/^mce_recovery=pass$/mce_recovery=fail/' \
    "$tmpdir/manual-mce/manual-evidence.ini"
seal_identity "$tmpdir/manual-mce"
expect_failure "manual MCE failure" \
    run_verifier "$tmpdir/manual-mce"

clone_case hike-stalled
sed -i \
    's/^hike_last_sample_sequence=250$/hike_last_sample_sequence=10/' \
    "$tmpdir/hike-stalled/manual-evidence.ini"
seal_identity "$tmpdir/hike-stalled"
expect_failure "hike did not persist while UI was closed" \
    run_verifier "$tmpdir/hike-stalled"

clone_case hike-db-forgery
python3 - \
    "$tmpdir/hike-db-forgery/export/home/ceres/.config/bolide-powerd/health.db" <<'PY'
import sqlite3
import sys

connection = sqlite3.connect(sys.argv[1])
try:
    connection.execute(
        "UPDATE health_samples SET value=value+1 WHERE metric='gps'")
    connection.commit()
finally:
    connection.close()
PY
rm -f "$tmpdir/hike-db-forgery/end-data.tar" \
    "$tmpdir/hike-db-forgery/end-data.tar.sha256"
"$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$tmpdir/hike-db-forgery/export" \
    --archive "$tmpdir/hike-db-forgery/end-data.tar" \
    --serial "$serial" >/dev/null
seal_identity "$tmpdir/hike-db-forgery"
expect_failure "forged persisted hike database" \
    run_verifier "$tmpdir/hike-db-forgery"

clone_case archive-forgery
printf 'forged\n' >>"$tmpdir/archive-forgery/end-data.tar"
seal_identity "$tmpdir/archive-forgery"
expect_failure "data archive sidecar forgery" \
    run_verifier "$tmpdir/archive-forgery"

printf '168-hour host-only evidence verifier tests: ok\n'
