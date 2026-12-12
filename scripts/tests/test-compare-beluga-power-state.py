"""Fixture coverage for boundary power attribution; never calls a real ADB."""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
BOOT_ID = "01234567-89ab-cdef-0123-456789abcdef"
EPOCH = 1_800_000_000
DAY = 86_400

SUSPEND_ATTRIBUTION_FIXTURES = {
    "stale": {
        "start_fail": 3,
        "end_fail": 3,
        "pinned": {
            "source": "debugfs",
            "last_failed_dev": "2310000.sdhci",
            "last_failed_errno": -16,
            "last_failed_step": "suspend",
        },
        "status": "no_new_failure",
        "candidate_eligible": False,
    },
    "missing": {
        "start_fail": 3,
        "end_fail": 4,
        "pinned": {
            "source": "missing",
            "last_failed_dev": None,
            "last_failed_errno": None,
            "last_failed_step": None,
        },
        "status": "attribution_missing",
        "candidate_eligible": False,
    },
    "positive": {
        "start_fail": 3,
        "end_fail": 4,
        "pinned": {
            "source": "debugfs",
            "last_failed_dev": "78d9000.usb",
            "last_failed_errno": -110,
            "last_failed_step": "suspend",
        },
        "status": "attributed_interval",
        "candidate_eligible": True,
    },
}


def sections(values):
    return "".join(f"=== {key} ===\n{value}\n" for key, value in values.items())


def dbus(value):
    return json.dumps({"type": "s", "data": [value if isinstance(value, str) else json.dumps(value)]})


def history_row(offset, level, connected=False, screen=False):
    return {
        "timestamp": EPOCH + offset, "level": level, "charging": connected,
        "charger_connected": connected, "screen_on": screen, "profile": "week",
        "workout_active": False,
    }


class PowerAttribution(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.start = self.root / "start"
        self.end = self.root / "end"
        self.write_capture(self.start)
        self.write_capture(self.end, end=True, history=[
            history_row(30, 80), history_row(DAY - 12, 77, screen=True),
            history_row(DAY, 99, connected=True),
        ])

    def write_capture(
        self, directory, *, end=False, boot=BOOT_ID, history=None, clock_jump=0,
        suspend_fail=3, failed_suspend=2, pinned=None, normalized_pinned=True,
        duration=DAY, powerd_fields=None,
    ):
        uptime = 1000 + (duration if end else 0)
        epoch = EPOCH + (duration if end else 0) + clock_jump
        rpm_lag = 10 if end else 3
        rpm_ticks = 100 + ((duration + 7) * 19_200_000 * 98 // 100 if end else 0)
        extra = 10 if end else 0
        pinned = pinned or SUSPEND_ATTRIBUTION_FIXTURES["stale"]["pinned"]
        pin_value = lambda key: pinned[key] if pinned[key] is not None else ""
        suspend_sections = {
            "/sys/kernel/debug/suspend_stats": (
                f"success: {12 + extra}\n"
                f"fail: {suspend_fail}\n"
                f"failed_suspend: {failed_suspend}\n"
                "failures:\n"
                f"  last_failed_dev:\t{pin_value('last_failed_dev')}\n"
                "\t\t\tolder.device\n"
                f"  last_failed_errno:\t{pin_value('last_failed_errno')}\n"
                "\t\t\t-5\n"
                f"  last_failed_step:\t{pin_value('last_failed_step')}\n"
                "\t\t\tresume\n"
            ),
            "/sys/kernel/debug/wakeup_sources": (
                f"name active_count event_count wakeup_count prevent_suspend_time\n"
                f"usb controller 1 3 {4 + extra} {30 + extra}"
            ),
        }
        if normalized_pinned:
            suspend_sections["suspend-attribution-pinned"] = (
                f"source={pinned['source']}\n"
                f"last_failed_dev={pin_value('last_failed_dev')}\n"
                f"last_failed_errno={pin_value('last_failed_errno')}\n"
                f"last_failed_step={pin_value('last_failed_step')}\n"
            )
        files = {
            "00-preflight.txt": "product=beluga\nadb_serial=TEST-123\n",
            "18-linux-attribution.txt": sections({
                "attribution-format": "1",
                "/proc/sys/kernel/random/boot_id": boot,
                "/proc/uptime": f"{uptime}.00 20.00",
                "device-epoch-seconds": epoch,
                "/proc/stat": f"cpu {1 + extra} 2 3 4 5 6 7 8 9\n\nctxt {100 + extra}",
                "/proc/interrupts": f" CPU0 CPU2\n 29: {10 + extra} 1 GIC usb\n Err: 0",
                "/proc/softirqs": f" CPU0 CPU2\n TIMER: {20 + extra} 2",
                "/proc/diskstats": f"179 0 mmcblk0 1 0 3 0 5 0 {70 + extra} 0 0 80 0",
                "/proc/net/dev": f"lo: {100 + extra} 10 0 0 0 0 0 0 100 10 0 0 0 0 0 0",
                "/proc/vmstat": f"pgfault {100 + extra}\npgmajfault 0",
                "/proc/pressure/memory": "READ_ERROR /proc/pressure/memory rc=1",
                "/sys/devices/system/cpu/cpufreq/policy0/stats/time_in_state": f"800000 {11 + extra}",
                "process-cpu-ticks": (
                    f"100\t2\t{10 + extra}\t1\tbolide powerd)\n"
                    f"101\t{3 if end else 2}\t3\t4\trecycled pid\n"
                    f"102\t2\t{1 if end else 8}\t1\trestarted counter"
                ),
                "attribution-complete-uptime": f"{uptime}.50",
            }),
            "09-wakeup-suspend.txt": sections(suspend_sections),
            "12-rpm-stats.txt": sections({
                "rpm-sample-uptime": uptime + rpm_lag,
                "/sys/kernel/debug/rpm_master_stats": (
                    f"APSS\n\txo_accumulated_duration:0x{rpm_ticks:x}\nMPSS\n\txo_count:0x1"
                ),
            }),
            "10-cpu-idle.txt": sections({
                "/sys/devices/system/cpu/cpu0/cpuidle/state1/time": 900 + extra,
            }),
            "04-usb-udc-gadget.txt": sections({
                "/sys/devices/platform/usb/power/runtime_active_time": 150 + extra,
                "/sys/class/android_usb/android0/state": "CONFIGURED",
                "/sys/devices/platform/soc/78d9000.usb/msm_otg/otg_state":
                    "B_PERIPHERAL",
            }),
            "19-powerd-attribution.txt": sections({
                "GetActiveProfile": dbus("week"),
                "GetDisplayState": dbus({"display_on": False, "battery": {
                    "level": 99 if end else 80, "charging": True, "charger_connected": True,
                }}),
                "GetHealthSettings": dbus({"steps": {"enabled": True}}),
                "GetSensorDiagnostics": dbus({"health": {"last_step_counter": 20 + extra}}),
                **({
                    "GetBatteryHistory": dbus(history),
                    "history-read-epoch-seconds": epoch + 15,
                } if history is not None else {}),
                **(powerd_fields or {}),
            }),
        }
        directory.mkdir(exist_ok=True)
        for name, contents in files.items():
            (directory / name).write_text(contents)
        (directory / "SHA256SUMS").write_text("".join(
            f"{hashlib.sha256(contents.encode()).hexdigest()}  {name}\n"
            for name, contents in files.items()
        ))

    def compare(
        self, *, check=True, steps_only=False, ten_minute_hr=False,
        engineering_4h=False,
    ):
        return subprocess.run(
            [sys.executable, str(SCRIPTS / "compare-beluga-power-state.py"),
             *(["--steps-only"] if steps_only else
               ["--steps-ten-minute-hr"] if ten_minute_hr else []),
             *(["--engineering-4h"] if engineering_4h else []),
             str(self.start), str(self.end)],
            capture_output=True, text=True, check=check,
        )

    def write_steps_window(
        self, drop, *, hours=50, steps_gained=40, after_reconnect=False,
        step_offset=0,
        hr_enabled=False, hr_valid=True, sensor_restart=False, start_percent=95,
        user_restart=False, shell_restart=False,
        screen_interior=False,
        wifi_enabled=False, other_lease=False, raw_missing=False, raw_stale=False,
        raw_mismatch=False, runtime_missing=False, runtime_changed=False,
        runtime_duplicate=False, optional_active=False, missing_consumer=False,
        unobserved_subsystems=False, unexpected_pil_state=False, optional_demand=False,
        dirty_step_boundary=None, step_recovery_cadence=600,
        step_recovery_coalesced=None, hr_wake_alarm_armed=None,
        hr_wake_alarm_fault="", extra_boundary_actions=False,
    ):
        duration = hours * 3600 + 42
        if step_recovery_coalesced is None:
            step_recovery_coalesced = hr_enabled
        if hr_wake_alarm_armed is None:
            hr_wake_alarm_armed = hr_enabled
        optional_consumers = {
            unit: "inactive" for unit in (
                "bolide-subsystem@wifi.service", "bolide-subsystem@bluetooth.service",
                "bolide-subsystem@modem.service", "bolide-subsystem@audio.service",
                "bolide-subsystem@gnss.service", "connman.service", "wpa_supplicant.service",
                "bluebinder.service", "bluetooth.service", "user:pulseaudio.service",
                "user:ngfd.service", "user:geoclue-providers-hybris.service",
            )
        }
        optional_consumers.update({
            "android:vendor.bluetooth-1-0": "not_reported", "android:gnss_service_becurx": "stopped",
            "android:rmt_storage": "not_reported", "optional-modules": "none",
        })
        if optional_active:
            optional_consumers["bluebinder.service"] = "active"
        if missing_consumer:
            optional_consumers.pop("android:rmt_storage")
        idle = {"state": "inactive", "hardware_state": "inactive"}
        states = dict.fromkeys(("wifi", "bluetooth", "modem", "audio", "gnss"), idle)
        states["sensors"] = {"state": "active", "hardware_state": "active"}
        if unobserved_subsystems:
            states["gnss"] = {"state": "unknown", "hardware_state": "unknown",
                             "hardware_reason": "not-requested"}
            states["wifi"] = {"state": "unknown", "hardware_state": "faulted",
                             "hardware_reason": "wcnss-state-not-offline:OFFLINING"}
        if unexpected_pil_state:
            states["wifi"] = {"state": "faulted", "hardware_state": "faulted",
                             "hardware_reason": "wcnss-state-not-offline:ONLINE"}
        for end, directory in ((False, self.start), (True, self.end)):
            self.write_capture(
                directory, duration=duration, end=end,
                history=(
                    [
                        history_row(30, start_percent, screen=True),
                        history_row(1800, start_percent, screen=screen_interior),
                        history_row(duration - 12, start_percent - drop, screen=True),
                        history_row(duration, 100, connected=True),
                    ] if not extra_boundary_actions else [
                        history_row(30, start_percent, screen=True),
                        history_row(1800, start_percent, screen=screen_interior),
                        history_row(duration - 42, start_percent - drop),
                        history_row(
                            duration - 30, start_percent - drop, connected=True),
                        history_row(
                            duration - 20, start_percent - drop, screen=True),
                        history_row(duration, 100, connected=True),
                    ]
                ) if end else None,
                powerd_fields={
                    "GetDisplayState": dbus({
                        "display_on": False, "state_status": "applied", "blank_policy": "profile",
                        "leases": [], "battery": {"level": 100 if end else start_percent,
                                                   "charging": True, "charger_connected": True},
                    }),
                    "GetProfile": dbus({
                        "id": "week",
                        "sensors": dict.fromkeys((
                            "heart_rate", "accelerometer", "gyroscope", "hrv", "spo2",
                            "barometer", "compass", "ambient_light", "gps",
                        ), "off"),
                        "radios": {name: {"state": "on" if name == "wifi" and wifi_enabled
                                          else "off"} for name in ("ble", "wifi", "lte", "nfc")},
                        "system": {"always_on_display": False, "tilt_to_wake": False,
                                   "background_sync": "off"},
                        "processes": {"audio_enabled": False, "pulseaudio": "stopped"},
                    }),
                    "GetHealthSettings": dbus({
                        "enabled": True, "steps": {"enabled": True},
                        "heart_rate": {
                            "enabled": hr_enabled,
                            "sampling_mode": "ten_minute_burst" if hr_enabled else "profile",
                            "cadence_seconds": 600 if hr_enabled else 0,
                        },
                        "hrv": {"enabled": False},
                        "spo2": {"enabled": False},
                    }),
                    "GetSensorDiagnostics": dbus({
                        "backend": "sensorfw", "backend_ready": True,
                        "leases": [
                            {"sensor": "step_count", "purpose": "daily-hardware-step-counter",
                             "caller": "bolide-powerd-health", "lease_id": "step-lease"},
                            *([{"sensor": "heart_rate"}] if other_lease else []),
                        ],
                        "applied": {"step_count": {
                            "state_verified": True,
                            "applied_interval_ms": step_recovery_cadence * 1000,
                        }},
                        "pending_sensor_states": [],
                        "subsystems": {
                            "initialized": True, "transitioning": False,
                            "intended": {"health": ["sensors", "wifi"] if optional_demand else ["sensors"]},
                            "applied": {"health": ["sensors"]}, "states": states,
                        },
                        "health": {
                            "running": True, "workout_active": False, "hr_burst_active": False,
                            "hr_misses": 1 + (int(end) if hr_enabled else 0),
                            "hr_cadence_seconds": 600 if hr_enabled else 0,
                            "hr_wake_alarm_armed": hr_wake_alarm_armed,
                            "hr_wake_alarm_fault": hr_wake_alarm_fault,
                            "last_hr_source_ts_ms": (
                                (EPOCH + duration - 60) * 1000
                                if end and hr_enabled and hr_valid
                                else (EPOCH - 60) * 1000
                                if hr_enabled else 0
                            ),
                            "step_state_dirty": dirty_step_boundary == ("end" if end else "start"),
                            "step_source": "sensorfw", "step_fault": "", "step_lease_id": "step-lease",
                            "step_recovery_cadence_seconds": step_recovery_cadence,
                            "step_recovery_coalesced": step_recovery_coalesced,
                            "last_step_counter": 100 + step_offset + (
                                steps_gained if end else 0),
                            "last_hardware_step_counter": 100 + (
                                steps_gained if end else 0),
                            "step_counter_offset": step_offset,
                            "last_step_source_ts_ms": (EPOCH + (
                                duration + (2 if after_reconnect else -10) if end else -2
                            )) * 1000,
                        },
                    }),
                    "sensor-service-invocations": "\n".join((
                        "bolide-powerd.service " + "a" * 32,
                        "sensorfwd.service " + ("c" if end and sensor_restart else "b") * 32,
                        "user@1000.service " + ("f" if end and user_restart else "d") * 32,
                        "user:bolide-shell.service " + ("f" if end and shell_restart else "e") * 32,
                    )),
                    "optional-consumers": "\n".join(f"{key}\t{value}" for key, value in optional_consumers.items()),
                    "runtime-payload-sha256": "\n".join(
                        ("b" if end and runtime_changed and index == 0 else "a") * 64 + f"  {path}"
                        for index, path in enumerate((
                            "/usr/bin/bolide-powerd", "/usr/bin/bolide-shell",
                            "/usr/lib/libbolide-fitness.so.1.0.0", "/usr/libexec/bolide-subsystemctl",
                            "/usr/sbin/mce", "/usr/sbin/sensorfwd",
                            "/usr/lib/sensord-qt5/libstepcountersensor-qt5.so",
                            "/usr/lib/sensord-qt5/libhybrisstepcounteradaptor-qt5.so",
                            "/usr/sbin/sensorfwd" if end and runtime_duplicate
                            else "/usr/lib/libhybrissensorfw-qt5.so.1.0.0",
                        )) if not (end and runtime_missing and index == 0)
                    ),
                    "raw-step-counter": ("(tu) 0 0" if end and raw_missing else
                        f"(tu) {1000000 + (1000000 if end and not raw_stale else 0)} "
                        f"{100 + (steps_gained + int(raw_mismatch) if end else 0)}"),
                },
            )

    def test_steps_only_compares_exact_target_with_gauge_resolution(self):
        for drop, expected, bounds in (
            (4, "within_target_for_this_window", [0.06, 0.1]),
            (5, "unresolved_at_gauge_resolution", [0.08, 0.12]),
            (7, "above_target_for_this_window", [0.12, 0.16]),
        ):
            with self.subTest(drop=drop):
                self.write_steps_window(drop)
                report = json.loads(self.compare(steps_only=True).stdout)
                result = report["steps_only_candidate"]
                self.assertEqual(result["status"], expected)
                self.assertEqual(result["issues"], [])
                self.assertEqual(result["hardware_counter_delta"], 40)
                self.assertTrue(result["installed_runtime_matches"])
                self.assertEqual(result["gauge_resolution_only_pp_per_hour"], bounds)
                self.assertEqual(report["measurement"], "boundary_diagnostics_not_endurance_proof")

    def test_native_boundary_preserves_lifecycle_veto_and_gauge_evidence(self):
        observer = {"state": "listening", "supplies": {"battery": {"events": 7}}}
        self.write_capture(self.end, end=True, powerd_fields={
            "GetCurrentState": dbus({
                "battery": {"charger_observer": observer},
                "user_lifecycle": {
                    "mode": "week", "applied": "off", "week_safe": False,
                    "leases_clear": False, "lease_veto": "alarm",
                    "demands": {"alarm": True},
                },
            }),
            "GetBatteryHealth": dbus({"current_now_ma": -23, "confidence": "low"}),
        })
        report = json.loads(self.compare().stdout)
        end = report["powerd"]["end"]
        self.assertEqual(end["charger_observer"], observer)
        self.assertEqual(end["user_lifecycle"]["lease_veto"], "alarm")
        self.assertFalse(end["user_lifecycle"]["week_safe"])
        self.assertEqual(end["battery_health"]["current_now_ma"], -23)
        self.assertEqual(report["powerd"]["start"]["user_lifecycle"], {})
        self.assertIsNone(report["powerd"]["start"]["battery_health"])
        self.assertEqual(report["measurement"], "boundary_diagnostics_not_endurance_proof")

    def test_native_boundary_rejects_malformed_lifecycle_evidence(self):
        self.write_capture(self.end, end=True, powerd_fields={
            "GetCurrentState": dbus({"user_lifecycle": "off"}),
        })
        result = self.compare(check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid powerd diagnostic object: user_lifecycle", result.stderr)

    def test_steps_with_ten_minute_hr_preserves_real_workload(self):
        self.write_steps_window(4, hr_enabled=True, hr_valid=True)
        report = json.loads(self.compare(ten_minute_hr=True).stdout)
        result = report["steps_ten_minute_hr_candidate"]
        self.assertEqual(result["status"], "incomplete_evidence")
        self.assertEqual(result["battery_only_status"], "within_target_for_this_window")
        self.assertTrue(any("90-95% 10-minute HR validity" in issue
                            for issue in result["issues"]))
        self.assertEqual(result["hr_sampling_mode"], "ten_minute_burst")
        self.assertTrue(result["fresh_hr_sample_observed"])
        self.assertFalse(result["hr_valid_rate_qualified"])

    def test_battery_window_rejects_warm_user_or_shell_replacement(self):
        for restart in ("user_restart", "shell_restart"):
            with self.subTest(restart=restart):
                self.write_steps_window(4, **{restart: True})
                result = json.loads(self.compare(steps_only=True).stdout)["steps_only_candidate"]
                self.assertEqual(result["status"], "incomplete_evidence")
                self.assertTrue(any("invocation" in issue for issue in result["issues"]))

    def test_steps_window_accepts_cumulative_hardware_offset(self):
        self.write_steps_window(4, step_offset=1898)
        report = json.loads(self.compare(steps_only=True).stdout)
        result = report["steps_only_candidate"]
        self.assertEqual(result["issues"], [])
        self.assertEqual(result["hardware_counter_delta"], 40)
        self.assertEqual(result["status"], "within_target_for_this_window")

        hr_preflight = [
            sys.executable, str(SCRIPTS / "compare-beluga-power-state.py"),
            "--steps-only-preflight", str(self.start),
        ]
        ready = subprocess.run(hr_preflight, capture_output=True, check=True)
        evidence = json.loads(ready.stdout)
        self.assertEqual(evidence["hardware_step_counter"], 1998)
        self.assertEqual(evidence["raw_hardware_step_counter"], 100)
        self.assertEqual(evidence["step_counter_offset"], 1898)

    def test_steps_with_ten_minute_hr_rejects_miss_only_window(self):
        self.write_steps_window(4, hr_enabled=True, hr_valid=False)
        report = json.loads(self.compare(ten_minute_hr=True).stdout)
        result = report["steps_ten_minute_hr_candidate"]
        self.assertEqual(result["status"], "incomplete_evidence")
        self.assertTrue(any("no accepted fresh 10-minute HR sample" in issue
                            for issue in result["issues"]))
        self.assertFalse(result["fresh_hr_sample_observed"])

    def test_steps_with_ten_minute_hr_requires_coalesced_recovery(self):
        for cadence, coalesced, expected_issue in (
            (300, True, "step recovery cadence is not the required 600 seconds"),
            (600, False, "step recovery is not coalesced with the HR wake"),
        ):
            with self.subTest(cadence=cadence, coalesced=coalesced):
                self.write_steps_window(
                    4, hr_enabled=True, hr_valid=True,
                    step_recovery_cadence=cadence,
                    step_recovery_coalesced=coalesced,
                )
                result = json.loads(self.compare(
                    ten_minute_hr=True
                ).stdout)["steps_ten_minute_hr_candidate"]
                self.assertEqual(result["status"], "incomplete_evidence")
                self.assertTrue(any(expected_issue in issue
                                    for issue in result["issues"]))

    def test_steps_with_ten_minute_hr_requires_suspend_alarm(self):
        for armed, fault in ((False, ""), (True, "wake_alarm_unavailable")):
            with self.subTest(armed=armed, fault=fault):
                self.write_steps_window(
                    4, hr_enabled=True, hr_valid=True,
                    hr_wake_alarm_armed=armed,
                    hr_wake_alarm_fault=fault,
                )
                result = json.loads(self.compare(
                    ten_minute_hr=True
                ).stdout)["steps_ten_minute_hr_candidate"]
                self.assertTrue(any(
                    "suspend-aware wake alarm" in issue
                    for issue in result["issues"]))

    def test_steps_with_ten_minute_hr_supports_four_hour_estimate(self):
        self.write_steps_window(
            4, hours=4, hr_enabled=True, hr_valid=True)
        result = json.loads(self.compare(
            ten_minute_hr=True, engineering_4h=True
        ).stdout)["steps_ten_minute_hr_candidate"]
        self.assertEqual(result["status"], "engineering_estimate_only")
        self.assertTrue(result["engineering_4h"])
        self.assertIn("battery_only_status", result)
        self.assertTrue(any("90-95% 10-minute HR validity" in issue
                            for issue in result["issues"]))

    def test_detached_manifest_uses_retained_start_without_watch_read(self):
        self.write_steps_window(
            4, hours=4, hr_enabled=True, hr_valid=True)
        manifest = self.root / "detached-start.txt"
        manifest.write_text("\n".join((
            f"boot_id={BOOT_ID}",
            "source_battery_percent=95",
            "source_device_uptime_seconds=1000",
            "raw_sensorfw_step_timestamp=0",
            "raw_sensorfw_step_count=0",
            "committed_step_baseline=100",
            f"powerd_payload_sha256={'a' * 64}",
            f"step_plugin_payload_sha256={'a' * 64}",
        )))
        report = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS / "compare-beluga-detached-start.py"),
                str(manifest), str(self.end),
            ],
            capture_output=True, text=True, check=True,
        )
        result = json.loads(report.stdout)
        self.assertEqual(result["status"], "engineering_estimate_only")
        self.assertEqual(result["issues"], [])
        self.assertEqual(result["battery_only_status"], "estimate_ready")
        self.assertFalse(result["step_continuity_qualified"])
        self.assertFalse(result["hr_valid_rate_qualified"])

    def test_detached_manifest_reports_extra_boundary_as_diagnostic_only(self):
        self.write_steps_window(
            4, hours=4, hr_enabled=True, hr_valid=True,
            extra_boundary_actions=True)
        manifest = self.root / "detached-multiple-boundary.txt"
        manifest.write_text("\n".join((
            f"boot_id={BOOT_ID}",
            "source_battery_percent=95",
            "source_device_uptime_seconds=1000",
            "raw_sensorfw_step_timestamp=0",
            "raw_sensorfw_step_count=0",
            "committed_step_baseline=100",
            f"powerd_payload_sha256={'a' * 64}",
            f"step_plugin_payload_sha256={'a' * 64}",
        )))
        report = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS / "compare-beluga-detached-start.py"),
                str(manifest), str(self.end),
            ],
            capture_output=True, text=True, check=True,
        )
        result = json.loads(report.stdout)
        self.assertEqual(
            result["status"], "diagnostic_estimate_only_nonqualifying")
        self.assertFalse(result["protocol"]["valid"])
        self.assertFalse(result["acceptance"])
        self.assertEqual(result["protocol"]["detached_period_count"], 2)
        self.assertIn(
            "prescribed end sequence is invalid",
            " ".join(result["issues"]))
        self.assertEqual(
            result["battery_only_status"], "diagnostic_estimate_ready")
        self.assertIn(
            "linear_extrapolated_pp_per_hour_nonproof", result)
        self.assertEqual(len(result["gauge_resolution_only_pp_per_hour"]), 2)
        self.assertEqual(
            result["apss"]["status"],
            "end_snapshot_only_no_retained_start_delta")
        self.assertIsNone(result["apss"]["xo_off_percent"])
        self.assertEqual(
            result["suspend"]["status"],
            "end_snapshot_only_no_retained_start_delta")

    def test_steps_only_requires_real_matching_low_power_window(self):
        for kwargs, expected_issue in (
            ({"hours": 8}, "need at least 48 hours"),
            ({"steps_gained": 0}, "no positive hardware counter delta"),
            ({"after_reconnect": True}, "last step observation is outside"),
            ({"sensor_restart": True}, "invocation IDs are missing or changed"),
            ({"hr_enabled": True}, "steps-only health settings are not verified"),
            ({"wifi_enabled": True}, "Week radio, display and audio policy is not verified"),
            ({"other_lease": True}, "dedicated step lease is not the only verified lease"),
            ({"raw_missing": True}, "no timestamped raw SensorFW step record"),
            ({"raw_stale": True}, "raw SensorFW step timestamp or count did not advance"),
            ({"raw_mismatch": True}, "powerd step counter does not match SensorFW"),
            ({"runtime_missing": True}, "installed software fingerprints are missing"),
            ({"runtime_duplicate": True}, "installed software fingerprints are missing"),
            ({"runtime_changed": True}, "installed power, sensor, or UI software changed"),
            ({"optional_active": True}, "optional software consumers are active or unverified: bluebinder.service"),
            ({"missing_consumer": True}, "optional software consumer readback is incomplete"),
            ({"unexpected_pil_state": True}, "wifi has no stable inactive-software observation"),
            ({"optional_demand": True}, "only the sensor subsystem must be requested and settled"),
            ({"start_percent": 100}, "need positive battery depletion starting below 100%"),
            ({"screen_interior": True}, "missing or incompatible workload evidence"),
        ):
            with self.subTest(**kwargs):
                self.write_steps_window(3, **kwargs)
                result = json.loads(self.compare(steps_only=True).stdout)["steps_only_candidate"]
                self.assertEqual(result["status"], "incomplete_evidence")
                self.assertTrue(any(expected_issue in issue for issue in result["issues"]))
                self.assertNotIn("gauge_resolution_only_pp_per_hour", result)

    def test_preflight_separates_software_inactivity_from_electrical_collapse(self):
        command = [sys.executable, str(SCRIPTS / "compare-beluga-power-state.py"),
                   "--steps-only-preflight", str(self.start)]
        self.write_steps_window(3, unobserved_subsystems=True)
        ready = subprocess.run(command, capture_output=True, check=True)
        result = json.loads(ready.stdout)
        self.assertEqual(result["status"], "ready_at_capture")
        self.assertEqual(result["issues"], [])
        self.assertFalse(result["electrical_collapse_verified"])
        self.assertEqual(result["optional_subsystems"]["wifi"]["hardware_state"], "faulted")
        measured = json.loads(self.compare(steps_only=True).stdout)["steps_only_candidate"]
        self.assertEqual(measured["status"], "within_target_for_this_window")
        self.assertFalse(measured["electrical_collapse_verified"])

        self.write_steps_window(3, start_percent=100, hr_enabled=True)
        invalid = subprocess.run(command, capture_output=True)
        self.assertEqual(invalid.returncode, 1)
        result = json.loads(invalid.stdout)
        self.assertEqual(result["status"], "not_ready")
        self.assertIn("steps-only health settings are not verified", result["issues"])

        self.write_steps_window(3, hr_enabled=True, hr_valid=True)
        hr_preflight = [
            sys.executable, str(SCRIPTS / "compare-beluga-power-state.py"),
            "--steps-ten-minute-hr-preflight", str(self.start),
        ]
        ready = subprocess.run(hr_preflight, capture_output=True, check=True)
        self.assertEqual(json.loads(ready.stdout)["status"], "ready_at_capture")

    def test_steps_only_rejects_uncommitted_counter_at_both_boundaries(self):
        preflight = [sys.executable, str(SCRIPTS / "compare-beluga-power-state.py"),
                     "--steps-only-preflight", str(self.start)]
        self.write_steps_window(3, dirty_step_boundary="start")
        result = subprocess.run(preflight, capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("powerd step counter is not durably committed",
                      json.loads(result.stdout)["issues"])

        self.write_steps_window(3, dirty_step_boundary="end")
        result = json.loads(self.compare(steps_only=True).stdout)["steps_only_candidate"]
        self.assertEqual(result["status"], "incomplete_evidence")
        self.assertIn("end: powerd step counter is not durably committed", result["issues"])

    def test_attribution_uses_same_boot_and_unplugged_endpoints(self):
        report = json.loads(self.compare().stdout)
        self.assertEqual(report["elapsed_device_uptime_seconds"], DAY)
        self.assertEqual(report["apss_xo_off_percent"], 98.0)
        self.assertEqual(report["battery"]["last_unplugged_percent"], 77)
        self.assertEqual(report["powerd"]["end"]["battery"]["level"], 99)
        self.assertEqual(report["battery"]["last_sample_to_reconnect_seconds"], 12)
        self.assertAlmostEqual(report["battery"]["percentage_points_per_hour"], 0.1251)
        self.assertAlmostEqual(report["battery"]["one_gauge_point_per_hour"], 0.0417)
        self.assertEqual(report["top_deltas"]["prevent_suspend_ms"],
                         {"usb controller/prevent_suspend_time_ms": 10})
        self.assertEqual(report["top_deltas"]["process_cpu_ticks"], {"bolide powerd) [100:2]": 10})
        self.assertEqual(report["counters"]["process_cpu_ticks"]["regressed"],
                         ["restarted counter [102:2]"])
        self.assertEqual(report["counters"]["process_cpu_ticks"]["after_only"], 1)
        self.assertEqual(report["counters"]["suspend"]["positive_deltas"], {"success": 10})
        self.assertEqual(report["counters"]["interrupts"]["positive_deltas"], {"29 GIC usb/CPU0": 10})
        self.assertEqual(report["top_deltas"]["storage_sectors_written"], {"mmcblk0/sectors_written": 10})
        self.assertIn("pressure_us", report["unavailable_counter_groups"])
        self.assertEqual(report["powerd"]["end"]["health_diagnostics"]["last_step_counter"], 30)

    def test_suspend_attribution_requires_new_comparable_failure_and_pinned_tuple(self):
        for name, fixture in SUSPEND_ATTRIBUTION_FIXTURES.items():
            with self.subTest(name=name):
                self.write_capture(
                    self.start,
                    suspend_fail=fixture["start_fail"],
                    pinned=fixture["pinned"],
                )
                self.write_capture(
                    self.end,
                    end=True,
                    suspend_fail=fixture["end_fail"],
                    pinned=fixture["pinned"],
                    history=[
                        history_row(30, 80),
                        history_row(DAY - 12, 77),
                        history_row(DAY, 99, connected=True),
                    ],
                )
                report = json.loads(self.compare().stdout)
                attribution = report["suspend_attribution"]
                self.assertEqual(attribution["status"], fixture["status"])
                self.assertEqual(
                    attribution["next_kernel_candidate"]["eligible"],
                    fixture["candidate_eligible"],
                )
                candidate = attribution["next_kernel_candidate"]
                if fixture["candidate_eligible"]:
                    self.assertIn(
                        "retain existing functionality",
                        candidate["action"],
                    )
                    self.assertEqual(candidate["target"], fixture["pinned"])
                else:
                    self.assertEqual(candidate["action"], "none")
                    self.assertIsNone(candidate["target"])
                scope = report["evidence_scope"]
                self.assertEqual(
                    scope["detached_sleep"]["in_window_capture_count"], 0
                )
                self.assertTrue(scope["detached_sleep"]["proved_from_battery_history"])
                self.assertEqual(
                    scope["capture_boundaries"]["start"]["android_usb_state"],
                    "CONFIGURED",
                )
                self.assertEqual(
                    scope["capture_boundaries"]["start"]["charger_connected"], True
                )
                if fixture["status"] == "attributed_interval":
                    self.assertEqual(
                        attribution["pinned"],
                        fixture["pinned"],
                    )
                    self.assertEqual(attribution["failure_delta"], 1)
                else:
                    self.assertNotIn("pinned", attribution)
                if fixture["status"] == "no_new_failure":
                    self.assertTrue(attribution["stale_pinned_suppressed"])

    def test_suspend_attribution_accepts_pre_normalized_debug_capture(self):
        fixture = SUSPEND_ATTRIBUTION_FIXTURES["positive"]
        self.write_capture(
            self.start,
            suspend_fail=fixture["start_fail"],
            pinned=fixture["pinned"],
            normalized_pinned=False,
        )
        self.write_capture(
            self.end,
            end=True,
            suspend_fail=fixture["end_fail"],
            pinned=fixture["pinned"],
            normalized_pinned=False,
            history=[
                history_row(30, 80),
                history_row(DAY - 12, 77),
                history_row(DAY, 99, connected=True),
            ],
        )
        attribution = json.loads(self.compare().stdout)["suspend_attribution"]
        self.assertEqual(attribution["status"], "attributed_interval")

    def test_connected_usb_ebusy_freeze_is_not_a_detached_lpm_candidate(self):
        pinned = dict(SUSPEND_ATTRIBUTION_FIXTURES["positive"]["pinned"])
        pinned["last_failed_errno"] = -16
        pinned["last_failed_step"] = "freeze"
        self.write_capture(
            self.start, suspend_fail=3, pinned=pinned, history=None)
        self.write_capture(
            self.end, end=True, suspend_fail=4, pinned=pinned, history=None)

        report = json.loads(self.compare().stdout)
        attribution = report["suspend_attribution"]
        self.assertEqual(attribution["status"], "connected_usb_ebusy_freeze")
        self.assertIn("active configured USB", attribution["reason"])
        self.assertTrue(attribution["pinned_complete"])
        self.assertFalse(attribution["next_kernel_candidate"]["eligible"])
        self.assertIsNone(attribution["next_kernel_candidate"]["target"])
        self.assertEqual(attribution["pinned"], pinned)

    def test_suspend_attribution_needs_detached_evidence_for_kernel_candidate(self):
        fixture = SUSPEND_ATTRIBUTION_FIXTURES["positive"]
        self.write_capture(
            self.start,
            suspend_fail=fixture["start_fail"],
            pinned=fixture["pinned"],
        )
        self.write_capture(
            self.end,
            end=True,
            suspend_fail=fixture["end_fail"],
            pinned=fixture["pinned"],
            history=None,
        )
        report = json.loads(self.compare().stdout)
        attribution = report["suspend_attribution"]
        self.assertEqual(attribution["status"], "attributed_interval")
        self.assertFalse(
            attribution["next_kernel_candidate"]["eligible"]
        )
        self.assertIn(
            "detached battery-history window",
            attribution["next_kernel_candidate"]["reason"],
        )

    def test_suspend_attribution_rejects_noncomparable_failure_intervals(self):
        for fail, failed_suspend in ((2, 2), (3, 3)):
            with self.subTest(fail=fail, failed_suspend=failed_suspend):
                self.write_capture(
                    self.end, end=True, suspend_fail=fail, failed_suspend=failed_suspend,
                )
                attribution = json.loads(self.compare().stdout)["suspend_attribution"]
                self.assertEqual(attribution["status"], "not_comparable")
                self.assertFalse(attribution["comparable"])
                self.assertNotIn("pinned", attribution)
                self.assertFalse(attribution["next_kernel_candidate"]["eligible"])

    def test_rejects_different_boot_and_corrupted_evidence(self):
        self.write_capture(self.end, end=True, boot=BOOT_ID[:-1] + "0")
        error = self.compare(check=False)
        self.assertNotEqual(error.returncode, 0)
        self.assertIn("same watch and boot", error.stderr)
        self.write_capture(self.end, end=True)
        (self.end / "18-linux-attribution.txt").write_text("wrong content")
        error = self.compare(check=False)
        self.assertNotEqual(error.returncode, 0)
        self.assertIn("checksum mismatch", error.stderr)

    def test_does_not_invent_battery_drain(self):
        no_drop = [
            history_row(30, 80), history_row(DAY - 12, 80),
            history_row(DAY, 99, connected=True),
        ]
        reconnected_twice = no_drop[:1] + [history_row(60, 80, connected=True)] + no_drop[1:]
        for history, jump, expected in (
            (no_drop, 0, "not_estimable"),
            (reconnected_twice, 0, "unavailable"),
            (no_drop, 3600, "unavailable"),
            (None, 0, "unavailable"),
        ):
            with self.subTest(expected=expected, clock_jump=jump, history=history):
                self.write_capture(self.end, end=True, history=history, clock_jump=jump)
                battery = json.loads(self.compare().stdout)["battery"]
                self.assertEqual(battery["status"], expected)
                self.assertNotIn("percentage_points_per_hour", battery)

    def test_capture_is_opt_in_bounded_and_serial_selected(self):
        fake = self.root / "adb"
        fake.write_text(f"#!{sys.executable}\n" + """\
import json
import os
import sys
from pathlib import Path

args = sys.argv[1:]
with open(os.environ["FAKE_CAPTURE_CALLS"], "a") as log:
    print(json.dumps(args), file=log)
if args == ["devices", "-l"]:
    print("List of devices attached\\nTEST-123 device\\nSECONDARY device")
elif args[:5] != ["-s", "TEST-123", "exec-out", "sh", "-c"]:
    sys.exit(97)
else:
    command = args[5]
    identity = {"getprop ro.product.device": "beluga", "getprop ro.serialno": "TEST-123", "id -u": "0"}
    fixtures = {
        "attribution-format": "18-linux-attribution.txt",
        "read_powerd GetSensorDiagnostics": "19-powerd-attribution.txt",
        "/sys/kernel/debug/wakeup_sources": "09-wakeup-suspend.txt",
        "rpm-sample-uptime": "12-rpm-stats.txt",
    }
    match = next((file for marker, file in fixtures.items() if marker in command), None)
    if command in identity:
        print(identity[command])
    elif match is not None:
        print((Path(os.environ["FAKE_CAPTURE_FIXTURE"]) / match).read_text(), end="")
    else:
        print("MISSING /fixture/unavailable")
""")
        fake.chmod(0o700)
        calls_path = self.root / "calls"
        env = {
            **os.environ, "ADB_BIN": str(fake), "FAKE_CAPTURE_CALLS": str(calls_path),
            "FAKE_CAPTURE_FIXTURE": str(self.end),
        }
        command = [
            "bash", str(SCRIPTS / "capture-beluga-power-state.sh"), "--adb-serial", "TEST-123",
            "--output-dir", str(self.root), "--attribution", "--battery-history-hours", "72",
        ]
        dry = subprocess.run(command + ["--dry-run"], env=env, capture_output=True, check=True)
        self.assertIn(b"18-linux-attribution", dry.stdout)
        self.assertIn(b"suspend-attribution-pinned", dry.stdout)
        self.assertFalse(calls_path.exists())
        invalid = subprocess.run(command[:-1] + ["73"], env=env, capture_output=True)
        self.assertNotEqual(invalid.returncode, 0)
        self.assertFalse(calls_path.exists())
        subprocess.run(command, env=env, capture_output=True, check=True)
        calls = [json.loads(line) for line in calls_path.read_text().splitlines()]
        self.assertEqual(calls[0], ["devices", "-l"])
        self.assertTrue(all(args[:5] == ["-s", "TEST-123", "exec-out", "sh", "-c"] for args in calls[1:]))
        reads = [args[5] for args in calls[4:]]
        self.assertEqual(sum("/proc/stat /proc/interrupts" in read for read in reads), 1)
        self.assertEqual(sum('read_powerd GetBatteryHistory i "$BATTERY_HISTORY_HOURS"'
                             in read and "BATTERY_HISTORY_HOURS=72" in read for read in reads), 1)
        self.assertEqual(sum("read_powerd GetProfile s week" in read
                             and "sensor-service-invocations" in read for read in reads), 1)
        self.assertTrue(all("--auto-start=no" in read for read in reads if "busctl " in read))
        self.assertTrue(all("dbus-send " not in read for read in reads))
        capture = next(self.root.glob("beluga-power-state-*"))
        self.assertTrue((capture / "18-linux-attribution.txt").is_file())
        self.assertIn(
            "suspend-attribution-pinned",
            (capture / "09-wakeup-suspend.txt").read_text(),
        )
        self.assertIn("19-powerd-attribution.txt", (capture / "SHA256SUMS").read_text())
        self.end = capture
        report = json.loads(self.compare().stdout)
        self.assertEqual(report["apss_xo_off_percent"], 98.0)
        self.assertEqual(report["battery"]["last_unplugged_percent"], 77)


if __name__ == "__main__":
    unittest.main()
