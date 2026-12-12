#!/usr/bin/env python3
"""Compare two boundary captures offline without contacting the watch."""

import argparse
import hashlib
import json
import re
from decimal import Decimal
from itertools import islice
from pathlib import Path

RPM_MASTER_PATHS = (
    "/sys/kernel/debug/rpm_master_stats",
    "/sys/kernel/debug/msm_rpm_master_stats",
)
SUSPEND_FAILURE_KEYS = (
    "fail", "failed_freeze", "failed_prepare", "failed_suspend",
    "failed_suspend_late", "failed_suspend_noirq", "failed_resume",
    "failed_resume_early", "failed_resume_noirq",
)
SUSPEND_PINNED_KEYS = (
    "last_failed_dev", "last_failed_errno", "last_failed_step",
)
SUSPEND_FAILURE_DELTA_THRESHOLD = 1
APSS_XO_OFF_TARGET_PERCENT = 97.0
STEPS_ONLY_TARGET = Decimal("0.1")
STEPS_ONLY_MIN_SECONDS = 48 * 3600
SHORT_ENGINEERING_MIN_SECONDS = 3 * 3600
SHORT_ENGINEERING_MAX_SECONDS = 4 * 3600
STEPS_BOUNDARY_GAP_SECONDS = 5 * 60
STEP_RUNTIME_UNITS = (
    "bolide-powerd.service", "sensorfwd.service",
    "user@1000.service", "user:bolide-shell.service",
)
STEP_RUNTIME_PAYLOADS = {
    "/usr/bin/bolide-powerd", "/usr/bin/bolide-shell",
    "/usr/lib/libbolide-fitness.so.1.0.0", "/usr/libexec/bolide-subsystemctl",
    "/usr/sbin/mce", "/usr/sbin/sensorfwd", "/usr/lib/libhybrissensorfw-qt5.so.1.0.0",
    "/usr/lib/sensord-qt5/libstepcountersensor-qt5.so",
}
STEP_OPTIONAL_SYSTEM_UNITS = {
    *(f"bolide-subsystem@{name}.service" for name in ("wifi", "bluetooth", "modem", "audio", "gnss")),
    "connman.service", "wpa_supplicant.service", "bluebinder.service", "bluetooth.service",
    "user:pulseaudio.service", "user:ngfd.service", "user:geoclue-providers-hybris.service",
}
STEP_OPTIONAL_ANDROID = {"android:vendor.bluetooth-1-0", "android:gnss_service_becurx",
                         "android:rmt_storage"}
EXPECTED_COUNTERS = (
    "cpu_ticks", "process_cpu_ticks", "cpu_frequency_ticks", "cpu_idle",
    "scheduler", "interrupts", "softirqs", "disk", "network", "vm_events",
    "pressure_us", "suspend", "wake_sources", "rpm", "device_runtime_ms",
)


def sections(text):
    parts = re.split(r"^=== (.+) ===$", text, flags=re.MULTILINE)
    result = {}
    for name, body in zip(parts[1::2], parts[2::2]):
        result.setdefault(name, body.strip())
    return result


def uint(text):
    return int(text) if re.fullmatch(r"[0-9]+", text) else None


def decimal_seconds(text):
    return Decimal(text) if re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", text) else None


def signed_int(text):
    return int(text) if re.fullmatch(r"-?[0-9]+", text) else None


def evidence_value(text):
    value = text.strip()
    if not value or value.startswith((
            "MISSING ", "TIMEOUT ", "READ_ERROR ", "CAPTURE_ERROR ")):
        return None
    return value


class Capture:
    def __init__(self, directory):
        self.directory = directory
        self.checksums = {}
        for line in (directory / "SHA256SUMS").read_text().splitlines():
            digest, sep, name = line.partition("  ")
            if not sep or not re.fullmatch(r"[a-f0-9]{64}", digest) or name in self.checksums:
                raise ValueError(f"{directory}: invalid checksum manifest")
            self.checksums[name] = digest
        identity = dict(
            line.split("=", 1) for line in self.read("00-preflight.txt").splitlines()
            if "=" in line
        )
        self.serial = identity.get("adb_serial")
        self.product = identity.get("product")
        self.artifacts = {
            fields[0]: fields[1]
            for line in self.read("17-host-artifacts.txt", required=False).splitlines()
            if len(fields := line.split("\t")) >= 2
        }
        self.linux = sections(self.read("18-linux-attribution.txt"))
        if self.linux.get("attribution-format") != "1":
            raise ValueError(f"{directory}: expected an --attribution capture")
        self.boot = self.linux.get("/proc/sys/kernel/random/boot_id", "")
        self.epoch = uint(self.linux.get("device-epoch-seconds", ""))
        uptime = self.linux.get("/proc/uptime", "").split()
        self.uptime = decimal_seconds(uptime[0]) if uptime else None
        completed = decimal_seconds(self.linux.get("attribution-complete-uptime", ""))
        if (not self.serial or self.product != "beluga"
                or not re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", self.boot)
                or self.epoch is None or self.uptime is None
                or completed is None or completed < self.uptime):
            raise ValueError(f"{directory}: incomplete identity or boundary counters")
        self.capture_seconds = float(completed - self.uptime)
        self.powerd = sections(self.read("19-powerd-attribution.txt", required=False))
        self.rpm = sections(self.read("12-rpm-stats.txt", required=False))
        self.rpm_uptime = decimal_seconds(self.rpm.get("rpm-sample-uptime", ""))
        self.rpm_source = next(
            (path for path in RPM_MASTER_PATHS if re.search(
                r"^APSS$", self.rpm.get(path, ""), flags=re.MULTILINE)),
            None,
        )

    def read(self, name, required=True):
        path = self.directory / name
        if not path.exists() and not required and name not in self.checksums:
            return ""
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"{self.directory}: missing or non-regular {name}")
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != self.checksums.get(name):
            raise ValueError(f"{self.directory}: checksum mismatch for {name}")
        return data.decode("utf-8", errors="replace")

    def dbus(self, name):
        reply = self.powerd.get(name, "")
        if not reply or reply.startswith(f"UNAVAILABLE {name}"):
            return None
        envelope = json.loads(reply)
        if (not isinstance(envelope, dict) or envelope.get("type") != "s"
                or not isinstance(data := envelope.get("data"), list)
                or len(data) != 1 or not isinstance(data[0], str)):
            raise ValueError(f"{self.directory}: invalid D-Bus reply for {name}")
        if name == "GetActiveProfile":
            return data[0]
        result = json.loads(data[0])
        expected_type = list if name == "GetBatteryHistory" else dict
        if not isinstance(result, expected_type):
            raise ValueError(f"{self.directory}: malformed payload for {name}")
        return result


def suspend_pinned(capture):
    sleep = sections(capture.read("09-wakeup-suspend.txt", required=False))
    normalized = sleep.get("suspend-attribution-pinned", "")
    if normalized:
        fields = dict(
            line.split("=", 1) for line in normalized.splitlines()
            if "=" in line
        )
        source = fields.get("source")
        result = {
            key: evidence_value(fields.get(key, ""))
            for key in SUSPEND_PINNED_KEYS
        }
        result["source"] = source if source in {"sysfs", "debugfs"} else "missing"
    else:
        result = dict.fromkeys(SUSPEND_PINNED_KEYS)
        sysfs_values = {}
        for key in SUSPEND_PINNED_KEYS:
            sysfs_values[key] = evidence_value(
                sleep.get(f"/sys/power/suspend_stats/{key}", "")
            )
        if all(sysfs_values.values()):
            result.update(sysfs_values)
            result["source"] = "sysfs"
        else:
            debug = sleep.get("/sys/kernel/debug/suspend_stats", "")
            for key in SUSPEND_PINNED_KEYS:
                match = re.search(
                    rf"^[ \t]+{re.escape(key)}:[ \t]*(.*?)$",
                    debug, flags=re.MULTILINE,
                )
                result[key] = evidence_value(match.group(1) if match else "")
            result["source"] = "debugfs" if any(result.values()) else "missing"
    errno = signed_int(result.get("last_failed_errno") or "")
    result["last_failed_errno"] = errno
    return result


def counters(capture):
    result = {}

    def add(group, key, value):
        number = uint(value)
        if number is not None:
            result.setdefault(group, {})[key] = number

    for line in capture.linux.get("/proc/stat", "").splitlines():
        fields = line.split()
        if not fields:
            continue
        key, *values = fields
        if re.fullmatch(r"cpu[0-9]*", key):
            # guest and guest_nice are already included in user and nice.
            names = "user nice system idle iowait irq softirq steal".split()
            for name, value in zip(names, values):
                add("cpu_ticks", f"{key}/{name}", value)
        elif key in {"ctxt", "processes"} and values:
            add("scheduler", key, values[0])

    for node, group in (("/proc/interrupts", "interrupts"), ("/proc/softirqs", "softirqs")):
        lines = capture.linux.get(node, "").splitlines()
        cpus = lines[0].split() if lines else []
        if not cpus or not all(re.fullmatch(r"CPU[0-9]+", cpu) for cpu in cpus):
            continue
        for line in lines[1:]:
            key, sep, rest = line.partition(":")
            parts = rest.split(maxsplit=len(cpus))
            if sep and len(parts) >= len(cpus):
                label = " ".join([key.strip(), *parts[len(cpus):]])
                for cpu, value in zip(cpus, parts):
                    add(group, f"{label}/{cpu}", value)

    for line in capture.linux.get("process-cpu-ticks", "").splitlines():
        fields = line.split("\t")
        if len(fields) == 5:
            pid, started, user, system, name = fields
            if all(uint(field) is not None for field in (pid, started, user, system)):
                add("process_cpu_ticks", f"{name} [{pid}:{started}]", str(int(user) + int(system)))

    disk_metrics = {
        3: "reads", 5: "sectors_read", 7: "writes", 9: "sectors_written",
        11: "io_time_ms",
    }
    for line in capture.linux.get("/proc/diskstats", "").splitlines():
        fields = line.split()
        if len(fields) > 11:
            for index, metric in disk_metrics.items():
                add("disk", f"{fields[2]}/{metric}", fields[index])

    for line in capture.linux.get("/proc/net/dev", "").splitlines():
        name, sep, body = line.partition(":")
        values = body.split()
        if sep and len(values) >= 16:
            for index, metric in ((0, "rx_bytes"), (1, "rx_packets"), (8, "tx_bytes"), (9, "tx_packets")):
                add("network", f"{name.strip()}/{metric}", values[index])

    for line in capture.linux.get("/proc/vmstat", "").splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[0] in {"pgfault", "pgmajfault", "pswpin", "pswpout"}:
            add("vm_events", *fields)

    for node, body in capture.linux.items():
        if node.endswith("/stats/time_in_state"):
            for frequency, duration in re.findall(r"^([0-9]+)\s+([0-9]+)$", body, re.MULTILINE):
                add("cpu_frequency_ticks", f"{node}/{frequency}_kHz", duration)
        elif node.startswith("/proc/pressure/"):
            for kind, total in re.findall(r"^(some|full) .+ total=([0-9]+)$", body, re.MULTILINE):
                add("pressure_us", f"{node.rsplit('/', 1)[1]}/{kind}", total)

    sleep = sections(capture.read("09-wakeup-suspend.txt", required=False))
    for node, body in sleep.items():
        if node.startswith("/sys/power/suspend_stats/"):
            add("suspend", node.rsplit("/", 1)[1], body.split("\n", 1)[0])
    debug = sleep.get("/sys/kernel/debug/suspend_stats", "")
    for name, value in re.findall(r"^(success|fail|failed_[a-z_]+):\s*([0-9]+)$", debug, re.MULTILINE):
        if name not in result.get("suspend", {}):
            add("suspend", name, value)
    wake = sleep.get("/sys/kernel/debug/wakeup_sources", "").splitlines()
    header = wake[0].split() if wake else []
    if header and header[0] == "name":
        for line in wake[1:]:
            row = line.rsplit(None, len(header) - 1)
            if len(row) == len(header):
                for column, value in zip(header[1:], row[1:]):
                    if column in {"active_count", "event_count", "wakeup_count", "expire_count",
                                  "total_time", "prevent_suspend_time"}:
                        metric = column + "_ms" if column.endswith("_time") else column
                        add("wake_sources", f"{row[0].strip()}/{metric}", value)

    rpm_data = capture.rpm.get(capture.rpm_source, "")
    rpm_parts = re.split(r"^([A-Z][A-Z0-9_]*)$", rpm_data, flags=re.MULTILINE)
    for master, body in zip(rpm_parts[1::2], rpm_parts[2::2]):
        for name, value in re.findall(
            r"^\s*(xo_accumulated_duration|xo_count):0x([a-fA-F0-9]+)$", body, re.MULTILINE
        ):
            result.setdefault("rpm", {})[f"{master}/{name}"] = int(value, 16)

    for filename in (
        "03-power-supplies.txt", "04-usb-udc-gadget.txt", "06-msm-subsystems.txt",
        "08-touch-cyttsp.txt", "10-cpu-idle.txt", "14-storage-runtime.txt",
        "15-gpu-venus-runtime.txt",
    ):
        for node, body in sections(capture.read(filename, required=False)).items():
            value = body.split("\n", 1)[0]
            if node.endswith(("/runtime_active_time", "/runtime_suspended_time")):
                add("device_runtime_ms", node, value)
            elif re.search(r"/cpuidle/state[0-9]+/(time|usage)$", node):
                add("cpu_idle", node + ("_us" if node.endswith("/time") else "_count"), value)
    return result


def delta(before, after):
    matched = before.keys() & after.keys()
    changes = {key: after[key] - before[key] for key in matched if after[key] > before[key]}
    return {
        "positive_deltas": dict(sorted(changes.items(), key=lambda pair: (-pair[1], pair[0]))),
        "matched": len(matched),
        "before_only": len(before.keys() - after.keys()),
        "after_only": len(after.keys() - before.keys()),
        "regressed": sorted(key for key in matched if after[key] < before[key]),
    }


def battery_window(before, after, seconds):
    history = after.dbus("GetBatteryHistory")
    history_epoch = uint(after.powerd.get("history-read-epoch-seconds", ""))
    if history is None or history_epoch is None:
        return {"status": "unavailable", "reason": "end capture has no battery history"}
    if history_epoch < after.epoch or abs((after.epoch - before.epoch) - seconds) > 5:
        return {"status": "unavailable", "reason": "device clock changed relative to uptime"}
    rows = []
    for row in history:
        if not isinstance(row, dict) or type(row.get("timestamp")) is not int:
            raise ValueError(f"{after.directory}: invalid battery history timestamp")
        if before.epoch <= row["timestamp"] <= history_epoch:
            if (type(row.get("level")) is not int or not 0 <= row["level"] <= 100
                    or type(row.get("charging")) is not bool
                    or type(row.get("charger_connected")) is not bool):
                return {"status": "unavailable", "reason": "missing or invalid battery/charger fields"}
            if rows and row["timestamp"] < rows[-1]["timestamp"]:
                return {"status": "unavailable", "reason": "battery timestamps are out of order"}
            rows.append(row)

    runs = []
    detached = []
    for row in rows:
        if row["charger_connected"] or row["charging"]:
            if detached:
                runs.append((detached, row))
                detached = []
        else:
            detached.append(row)
    if detached or len(runs) != 1 or not runs[0][1]["charger_connected"]:
        return {"status": "unavailable", "reason": "expected one unplugged period followed by reconnect"}

    samples, reconnect = runs[0]
    first, last = samples[0], samples[-1]
    sampled_seconds = last["timestamp"] - first["timestamp"]
    drop = first["level"] - last["level"]
    result = {
        "status": "estimate_only",
        "first_unplugged_percent": first["level"],
        "last_unplugged_percent": last["level"],
        "first_unplugged_epoch": first["timestamp"],
        "last_unplugged_epoch": last["timestamp"],
        "reconnect_epoch": reconnect["timestamp"],
        "sampled_seconds": sampled_seconds,
        "start_capture_to_first_sample_seconds": first["timestamp"] - before.epoch,
        "last_sample_to_reconnect_seconds": reconnect["timestamp"] - last["timestamp"],
        "end_capture_minus_reconnect_seconds": after.epoch - reconnect["timestamp"],
        "unplugged_screen_on_samples": (
            sum(row["screen_on"] for row in samples)
            if all(type(row.get("screen_on")) is bool for row in samples) else None
        ),
        "sample_profiles": sorted({row["profile"] for row in samples
                                   if isinstance(row.get("profile"), str) and row["profile"]}),
        "all_unplugged_samples_in_week": all(row.get("profile") == "week" for row in samples),
        "all_unplugged_samples_without_workout": all(row.get("workout_active") is False
                                                     for row in samples),
        "interior_screen_on_samples": (
            sum(row["screen_on"] for row in samples
                if first["timestamp"] + STEPS_BOUNDARY_GAP_SECONDS < row["timestamp"]
                < last["timestamp"] - STEPS_BOUNDARY_GAP_SECONDS)
            if all(type(row.get("screen_on")) is bool for row in samples) else None
        ),
        "drop_percentage_points": drop,
        "samples": len(samples),
    }
    if sampled_seconds > 0:
        result["one_gauge_point_per_hour"] = round(3600 / sampled_seconds, 4)
    if sampled_seconds > 0 and drop > 0:
        result["percentage_points_per_hour"] = round(drop * 3600 / sampled_seconds, 4)
    else:
        result.update(status="not_estimable", reason="no positive gauge drop between distinct unplugged samples")
    return result


def usb_boundary(capture, powerd):
    usb = sections(capture.read("04-usb-udc-gadget.txt", required=False))
    battery = powerd.get("battery", {})

    def value(node):
        return evidence_value(usb.get(node, ""))

    return {
        "capture_transport": "adb",
        "charger_connected": battery.get("charger_connected"),
        "charging": battery.get("charging"),
        "android_usb_state": value("/sys/class/android_usb/android0/state"),
        "otg_state": value(
            "/sys/devices/platform/soc/78d9000.usb/msm_otg/otg_state"
        ),
        "runtime_status": value(
            "/sys/devices/platform/soc/78d9000.usb/power/runtime_status"
        ),
        "runtime_active_time": value(
            "/sys/devices/platform/soc/78d9000.usb/power/runtime_active_time"
        ),
        "runtime_suspended_time": value(
            "/sys/devices/platform/soc/78d9000.usb/power/runtime_suspended_time"
        ),
    }


def measurement_scope(before, after, battery, powerd):
    detached_proved = (
        battery.get("status") in {"estimate_only", "not_estimable"} and
        type(battery.get("sampled_seconds")) is int and
        battery["sampled_seconds"] > 0 and
        type(battery.get("first_unplugged_epoch")) is int and
        type(battery.get("last_unplugged_epoch")) is int and
        type(battery.get("reconnect_epoch")) is int
    )
    return {
        "capture_boundaries": {
            "start": usb_boundary(before, powerd["start"]),
            "end": usb_boundary(after, powerd["end"]),
        },
        "kernel_counter_interval": {
            "kind": "cumulative_adb_boundary_delta",
            "start_epoch": before.epoch,
            "end_epoch": after.epoch,
            "includes_connected_boundary_overhead": True,
        },
        "detached_sleep": {
            "proved_from_battery_history": detached_proved,
            "status": battery.get("status"),
            "sampled_seconds": battery.get("sampled_seconds"),
            "first_unplugged_epoch": battery.get("first_unplugged_epoch"),
            "last_unplugged_epoch": battery.get("last_unplugged_epoch"),
            "reconnect_epoch": battery.get("reconnect_epoch"),
            "in_window_capture_count": 0,
            "other_in_window_activity_verified": False,
        },
    }


def suspend_failure_interval(
        end_capture, start, end, battery, apss_off, start_usb, end_usb):
    start_suspend = start.get("suspend", {})
    end_suspend = end.get("suspend", {})
    start_fail = start_suspend.get("fail")
    end_fail = end_suspend.get("fail")
    stage_deltas = {
        key: end_suspend[key] - start_suspend[key]
        for key in SUSPEND_FAILURE_KEYS if key != "fail"
        and key in start_suspend and key in end_suspend
        and end_suspend[key] > start_suspend[key]
    }
    pinned = suspend_pinned(end_capture)
    detached_proved = (
        battery.get("status") in {"estimate_only", "not_estimable"} and
        type(battery.get("sampled_seconds")) is int and
        battery["sampled_seconds"] > 0
    )
    result = {
        "comparable": (
            type(start_fail) is int and type(end_fail) is int and end_fail >= start_fail
        ),
        "failure_delta": None,
        "stage_deltas": stage_deltas,
        "pinned_present": False,
        "pinned_complete": False,
    }
    if not result["comparable"]:
        result["status"] = "not_comparable"
        result["reason"] = "start/end fail counters are missing or regressed"
    else:
        result["failure_delta"] = end_fail - start_fail
        if result["failure_delta"] == 0 and stage_deltas:
            result["comparable"] = False
            result["status"] = "not_comparable"
            result["reason"] = (
                "failed-stage counters advanced while total fail did not"
            )
            result["stale_pinned_suppressed"] = any(
                pinned.get(key) is not None
                for key in SUSPEND_PINNED_KEYS
            )
        elif result["failure_delta"] == 0:
            result["status"] = "no_new_failure"
            result["reason"] = "comparable fail counter did not advance"
            result["stale_pinned_suppressed"] = any(
                pinned.get(key) is not None
                for key in SUSPEND_PINNED_KEYS
            )
        else:
            result["pinned_present"] = any(
                pinned[key] is not None for key in SUSPEND_PINNED_KEYS
            )
            result["pinned_complete"] = all(
                pinned[key] is not None for key in SUSPEND_PINNED_KEYS
            )
            if result["pinned_complete"]:
                result["pinned"] = {
                    "source": pinned["source"],
                    **{key: pinned[key] for key in SUSPEND_PINNED_KEYS},
                }
                connected_host = (
                    not detached_proved and
                    pinned["last_failed_dev"] == "78d9000.usb" and
                    pinned["last_failed_errno"] == -16 and
                    pinned["last_failed_step"] == "freeze" and
                    all(usb.get("android_usb_state") == "CONFIGURED" and
                        usb.get("charger_connected") is True
                        for usb in (start_usb, end_usb))
                )
                if connected_host:
                    result["status"] = "connected_usb_ebusy_freeze"
                    result["reason"] = (
                        "both boundaries were active configured USB; the "
                        "pinned -EBUSY freeze is not evidence for a detached LPM fault"
                    )
                else:
                    result["status"] = "attributed_interval"
            else:
                result["status"] = "attribution_missing"
                result["reason"] = (
                    "fail counter advanced without a complete "
                    "last_failed_dev/errno/step tuple"
                )

    candidate_eligible = (
        result["status"] == "attributed_interval" and
        result["failure_delta"] >= SUSPEND_FAILURE_DELTA_THRESHOLD and
        detached_proved
    )
    if candidate_eligible:
        candidate_reason = (
            "comparable failure delta and complete pinned tuple intersect "
            "a disconnected history window; target this tuple only"
        )
    elif result["status"] != "attributed_interval":
        candidate_reason = result.get(
            "reason", "no attributed suspend-failure interval")
    else:
        candidate_reason = (
            "pinned boundary failure lacks a proved detached battery-history window"
        )
    result["next_kernel_candidate"] = {
        "eligible": candidate_eligible,
        "target": (
            result.get("pinned") if candidate_eligible else None
        ),
        "reason": candidate_reason,
        "action": (
            "investigate one targeted kernel candidate for the pinned "
            "device/step/errno; retain existing functionality"
        ) if candidate_eligible else "none",
        "thresholds": {
            "minimum_failure_delta": SUSPEND_FAILURE_DELTA_THRESHOLD,
            "requires_complete_pinned_tuple": True,
            "requires_proved_detached_history": True,
            "maximum_in_window_capture_count": 0,
            "apss_xo_off_target_percent": APSS_XO_OFF_TARGET_PERCENT,
            "observed_apss_xo_off_percent": apss_off,
        },
    }
    return result


def summarize_powerd(capture):
    display = capture.dbus("GetDisplayState") or {}
    battery = object_field(display, "battery")
    current = capture.dbus("GetCurrentState") or {}
    lifecycle = object_field(current, "user_lifecycle")
    observer = object_field(object_field(current, "battery"), "charger_observer")
    diagnostics = capture.dbus("GetSensorDiagnostics") or {}
    health = object_field(diagnostics, "health")
    subsystems = object_field(object_field(diagnostics, "subsystems"), "states")
    hardware = {}
    for name in subsystems:
        state = object_field(subsystems, name)
        hardware[name] = {k: state[k] for k in ("state", "hardware_state", "hardware_reason")
                          if k in state}
    return {
        "profile": capture.dbus("GetActiveProfile"),
        "display": {k: display[k] for k in ("display_on", "raw_display_state", "state_status", "fault")
                    if k in display},
        "battery": {k: battery[k] for k in ("level", "charging", "charger_connected")
                    if k in battery},
        "battery_health": capture.dbus("GetBatteryHealth"),
        "charger_observer": observer,
        "user_lifecycle": {k: lifecycle[k] for k in (
            "mode", "desired", "applied", "reason", "demands",
            "leases_clear", "lease_veto", "week_safe",
            "startup_reconstruction_pending", "system_wake_pending",
        ) if k in lifecycle},
        "health_policy": capture.dbus("GetHealthSettings"),
        "health_diagnostics": {k: health[k] for k in (
            "last_step_counter", "last_hardware_step_counter",
            "step_counter_offset", "step_source", "step_fault", "hr_sampling_mode",
            "last_hr_source_ts_ms", "last_hr_quality", "hr_misses", "hr_duplicates_rejected",
            "step_recovery_cadence_seconds", "step_recovery_coalesced",
            "hr_cadence_seconds", "hr_wake_alarm_armed", "hr_wake_alarm_fault",
        ) if k in health},
        "subsystems": hardware,
    }


def object_field(data, name):
    result = data.get(name, {})
    if not isinstance(result, dict):
        raise ValueError(f"invalid powerd diagnostic object: {name}")
    return result


def apss_xo_off_percent(before, after, start, end):
    key = "APSS/xo_accumulated_duration"
    if (before.rpm_source is None or before.rpm_source != after.rpm_source
            or before.rpm_uptime is None or after.rpm_uptime is None):
        return None
    first, last = start.get("rpm", {}).get(key), end.get("rpm", {}).get(key)
    seconds = after.rpm_uptime - before.rpm_uptime
    if first is None or last is None or last < first or seconds <= 0:
        return None
    percent = (last - first) * 100 / (19_200_000 * seconds)
    return round(float(percent), 3) if percent <= 100 else None


def step_runtime_payloads(capture):
    payloads = {}
    for line in capture.powerd.get("runtime-payload-sha256", "").splitlines():
        match = re.fullmatch(r"([a-f0-9]{64})  (\S+)", line)
        if not match:
            return None
        sha, path = match.groups()
        if path in payloads:
            return None
        payloads[path] = sha
    return payloads if STEP_RUNTIME_PAYLOADS <= payloads.keys() else None


def optional_step_consumer_issues(capture):
    observed = {}
    for line in capture.powerd.get("optional-consumers", "").splitlines():
        name, sep, value = line.partition("\t")
        if not sep or name in observed:
            return ["optional software consumer readback is malformed or ambiguous"]
        observed[name] = value
    if observed.keys() != STEP_OPTIONAL_SYSTEM_UNITS | STEP_OPTIONAL_ANDROID | {"optional-modules"}:
        return ["optional software consumer readback is incomplete"]
    active_or_unknown = [
        *sorted(name for name in STEP_OPTIONAL_SYSTEM_UNITS if observed[name] != "inactive"),
        *sorted(name for name in STEP_OPTIONAL_ANDROID if observed[name] not in {"stopped", "not_reported"}),
    ]
    if observed["optional-modules"] != "none":
        active_or_unknown.append("optional-modules")
    return (["optional software consumers are active or unverified: " + ", ".join(active_or_unknown)]
            if active_or_unknown else [])


def has_only_sensor_requirements(owners):
    return (isinstance(owners, dict)
            and all(isinstance(bundles, list) and all(bundle == "sensors" for bundle in bundles)
                    for bundles in owners.values())
            and any(owners.values()))


def steps_boundary(capture, powerd, ten_minute_hr=False):
    problems = []
    policy = powerd["health_policy"] or {}
    profile = capture.dbus("GetProfile") or {}
    sensors = object_field(profile, "sensors")
    if (powerd["profile"] != "week" or profile.get("id") != "week" or not all(
            sensors.get(name) == "off" for name in (
                "heart_rate", "accelerometer", "gyroscope", "hrv", "spo2",
                "barometer", "compass", "ambient_light", "gps",
            ))):
        problems.append("Week base sensors are not verified off")
    radios = object_field(profile, "radios")
    system = object_field(profile, "system")
    processes = object_field(profile, "processes")
    if (any(object_field(radios, name).get("state") != "off"
            for name in ("ble", "wifi", "lte", "nfc"))
            or system.get("always_on_display") is not False
            or system.get("tilt_to_wake") is not False
            or system.get("background_sync") != "off"
            or processes.get("audio_enabled") is not False
            or processes.get("pulseaudio") != "stopped"):
        problems.append("Week radio, display and audio policy is not verified")
    hr = object_field(policy, "heart_rate")
    expected_health = (
        policy.get("enabled") is True
        and object_field(policy, "steps").get("enabled") is True
        and all(object_field(policy, metric).get("enabled") is False
                for metric in ("hrv", "spo2"))
    )
    if ten_minute_hr:
        expected_health = (
            expected_health and hr.get("enabled") is True
            and hr.get("sampling_mode") == "ten_minute_burst"
            and hr.get("cadence_seconds") == 600
        )
    else:
        expected_health = expected_health and hr.get("enabled") is False
    if not expected_health:
        problems.append(
            "steps+10-minute-HR health settings are not verified"
            if ten_minute_hr else
            "steps-only health settings are not verified"
        )
    diag = capture.dbus("GetSensorDiagnostics") or {}
    health = object_field(diag, "health")
    if (ten_minute_hr and
            (health.get("hr_cadence_seconds") != 600
             or health.get("hr_wake_alarm_armed") is not True
             or health.get("hr_wake_alarm_fault") != "")):
        problems.append(
            "10-minute HR is not armed with a healthy suspend-aware wake alarm"
        )
    leases = diag.get("leases")
    applied = object_field(diag, "applied")
    step = object_field(applied, "step_count")
    step_leases = [
        lease for lease in leases
        if isinstance(lease, dict) and lease.get("sensor") == "step_count"
    ] if isinstance(leases, list) else []
    allowed_sensors = {"step_count"}
    if ten_minute_hr:
        allowed_sensors.add("heart_rate")
    if (diag.get("backend") != "sensorfw" or diag.get("backend_ready") is not True
            or not isinstance(leases, list) or len(step_leases) != 1
            or not all(isinstance(lease, dict)
                       and lease.get("sensor") in allowed_sensors for lease in leases)
            or step_leases[0].get("purpose") != "daily-hardware-step-counter"
            or step_leases[0].get("caller") != "bolide-powerd-health"
            or not health.get("step_lease_id")
            or step_leases[0].get("lease_id") != health["step_lease_id"]
            or "step_count" not in applied
            or not set(applied) <= allowed_sensors
            or step.get("state_verified") is not True
            or type(step.get("applied_interval_ms")) is not int
            or step["applied_interval_ms"] != 600000
            or diag.get("pending_sensor_states") != []):
        problems.append(
            "dedicated step lease and optional 10-minute HR lease are not verified"
            if ten_minute_hr else
            "dedicated step lease is not the only verified lease"
        )
    if health.get("step_recovery_cadence_seconds") != 600:
        problems.append("step recovery cadence is not the required 600 seconds")
    if ten_minute_hr and health.get("step_recovery_coalesced") is not True:
        problems.append(
            "ten-minute step recovery is not coalesced with the HR wake"
        )
    subsystems = object_field(diag, "subsystems")
    states = object_field(subsystems, "states")
    optional_names = ("wifi", "bluetooth", "modem", "audio", "gnss")
    if (subsystems.get("initialized") is not True
            or subsystems.get("transitioning") is not False
            or object_field(states, "sensors").get("state") != "active"
            or any(not has_only_sensor_requirements(subsystems.get(field))
                   for field in ("intended", "applied"))):
        problems.append("only the sensor subsystem must be requested and settled")
    optional = {name: object_field(states, name) for name in optional_names}
    for name, state in optional.items():
        logical, hardware = state.get("state"), state.get("hardware_state")
        reason = state.get("hardware_reason")
        unobserved = logical == "unknown" and hardware == "unknown" and reason == "not-requested"
        # OFFLINING can be the pinned driver's untouched initial state. Record
        # it without certifying electrical collapse or accepting an active unit.
        pil_unresolved = (name in {"wifi", "modem"} and logical in {"unknown", "faulted"}
                          and hardware == "faulted" and reason == (
                              "wcnss-state-not-offline:OFFLINING" if name == "wifi"
                              else "modem-state-not-offline:OFFLINING"))
        terminal = ((logical, hardware) == ("inactive", "inactive")
                    or (logical, hardware) == ("degraded", "degraded"))
        if not (terminal or unobserved or pil_unresolved):
            problems.append(f"{name} has no stable inactive-software observation")
    problems.extend(optional_step_consumer_issues(capture))
    if (health.get("running") is not True or health.get("workout_active") is not False
            or health.get("hr_burst_active") is not False):
        problems.append(
            "background health boundary captured during an HR burst"
            if ten_minute_hr else
            "background health is not idle with HR off"
        )
    if health.get("step_state_dirty") is not False:
        problems.append("powerd step counter is not durably committed")

    count = health.get("last_step_counter")
    observed_ms = health.get("last_step_source_ts_ms")
    if (health.get("step_source") != "sensorfw" or health.get("step_fault") != ""
            or type(count) is not int or count < 0
            or type(observed_ms) is not int or observed_ms <= 0):
        problems.append("no valid SensorFW counter observation")
        count, observed_ms = None, None
    step_reply = re.fullmatch(r"\(tu\)[ \t]+([0-9]{1,20})[ \t]+([0-9]{1,10})",
                              capture.powerd.get("raw-step-counter", ""))
    raw = tuple(map(int, step_reply.groups())) if step_reply else None
    if raw is None or not 0 < raw[0] < 2**64 or not 0 <= raw[1] < 2**32:
        problems.append("no timestamped raw SensorFW step record")
        raw = None
    hardware = health.get("last_hardware_step_counter")
    offset = health.get("step_counter_offset")
    if "last_hardware_step_counter" in health or "step_counter_offset" in health:
        if (type(hardware) is not int or hardware < 0
                or type(offset) is not int or offset < 0
                or count is None or count != hardware + offset):
            problems.append(
                "powerd cumulative step state does not match hardware plus offset")
            count, hardware, offset = None, None, None
    elif count is not None:
        hardware, offset = count, 0
    if raw is not None and hardware is not None and raw[1] != hardware:
        problems.append(
            "powerd step counter does not match SensorFW hardware observation")

    invocation_entries = re.findall(
        r"^(\S+) ((?!0{32})[a-f0-9]{32})$", capture.powerd.get("sensor-service-invocations", ""),
        flags=re.MULTILINE,
    )
    invocations = dict(invocation_entries)
    if len(invocation_entries) != len(STEP_RUNTIME_UNITS) or invocations.keys() != set(STEP_RUNTIME_UNITS):
        invocations = None
    return problems, {
        "counter": count, "hardware_counter": hardware,
        "step_counter_offset": offset, "step_ms": observed_ms,
        "raw": raw, "health": health,
        "invocations": invocations, "optional_subsystems": {
            name: {key: state.get(key) for key in ("state", "hardware_state", "hardware_reason")}
            for name, state in optional.items()
        },
    }


def start_step_timestamp_valid(capture, observed_ms):
    return observed_ms is not None and abs(capture.epoch * 1000 - observed_ms) <= (
        STEPS_BOUNDARY_GAP_SECONDS * 1000)


def steps_only_preflight(capture, ten_minute_hr=False):
    powerd = summarize_powerd(capture)
    problems, boundary = steps_boundary(capture, powerd, ten_minute_hr)
    battery = powerd["battery"]
    level = battery.get("level")
    if battery.get("charger_connected") is not True or type(level) is not int or not 0 < level < 100:
        problems.append("need a connected start capture below 100% and above empty")
    display = capture.dbus("GetDisplayState") or {}
    if (display.get("state_status") != "applied" or display.get("display_on") is not False
            or display.get("blank_policy") != "profile" or display.get("leases") != []):
        problems.append("display must be applied off without a display input lease")
    if boundary["step_ms"] is not None and not start_step_timestamp_valid(capture, boundary["step_ms"]):
        problems.append("step baseline is older than the measurement boundary")
    if boundary["invocations"] is None:
        problems.append("powerd and SensorFW invocation IDs are missing or invalid")
    if step_runtime_payloads(capture) is None:
        problems.append("installed software fingerprints are missing or invalid")
    if capture.rpm_uptime is None or "APSS/xo_accumulated_duration" not in counters(capture).get("rpm", {}):
        problems.append("APSS XO-off residency counter is unavailable")
    return {
        "status": "not_ready" if problems else "ready_at_capture",
        "issues": problems,
        "battery_percent": level,
        "hardware_step_counter": boundary["counter"],
        "raw_hardware_step_counter": boundary["hardware_counter"],
        "step_counter_offset": boundary["step_counter_offset"],
        "optional_subsystems": boundary["optional_subsystems"],
        "electrical_collapse_verified": False,
    }


def steps_only_candidate(
        before, after, report, ten_minute_hr=False,
        engineering_4h=False):
    problems = []
    battery = report["battery"]
    start_payloads = step_runtime_payloads(before)
    end_payloads = step_runtime_payloads(after)
    if start_payloads is None or end_payloads is None:
        problems.append("installed software fingerprints are missing or invalid at a boundary")
    elif start_payloads != end_payloads:
        problems.append("installed power, sensor, or UI software changed between boundaries")
    boundaries = []
    for label, capture in (("start", before), ("end", after)):
        issues, boundary = steps_boundary(
            capture, report["powerd"][label], ten_minute_hr)
        problems.extend(f"{label}: {issue}" for issue in issues)
        boundaries.append(boundary)
    start, end = boundaries
    if start["step_ms"] is not None and not start_step_timestamp_valid(before, start["step_ms"]):
        problems.append("start: step baseline is older than the measurement boundary")
    if end["step_ms"] is not None and not (
            battery.get("first_unplugged_epoch", after.epoch) * 1000 <= end["step_ms"]
            < battery.get("reconnect_epoch", after.epoch) * 1000):
        problems.append("end: last step observation is outside the logged unplugged window")
    if start["optional_subsystems"] != end["optional_subsystems"]:
        problems.append("optional subsystem observations changed between boundaries")
    if start["invocations"] is None or start["invocations"] != end["invocations"]:
        problems.append("powerd and SensorFW invocation IDs are missing or changed")
    if start["step_counter_offset"] != end["step_counter_offset"]:
        problems.append("step counter reboot offset changed inside the window")
    for metric in ("hr_misses", "last_hr_source_ts_ms"):
        initial, final = [boundary["health"].get(metric) for boundary in boundaries]
        if ten_minute_hr:
            if type(initial) is not int or type(final) is not int or final < initial:
                problems.append(f"10-minute HR accounting regressed at the boundaries: {metric}")
        elif type(initial) is not int or type(final) is not int or initial != final:
            problems.append(f"HR activity is not ruled out at the boundaries: {metric}")
    hr_valid_sample_observed = False
    if ten_minute_hr:
        initial = start["health"].get("last_hr_source_ts_ms")
        final = end["health"].get("last_hr_source_ts_ms")
        hr_valid_sample_observed = (
            type(initial) is int and type(final) is int and final > initial
        )
        if not hr_valid_sample_observed:
            problems.append("no accepted fresh 10-minute HR sample in the window")
    delta_steps = (end["counter"] - start["counter"]
                   if start["counter"] is not None and end["counter"] is not None else None)
    if delta_steps is None or delta_steps <= 0:
        problems.append("no positive hardware counter delta")
    if (start["raw"] is not None and end["raw"] is not None
            and any(last <= first for first, last in zip(start["raw"], end["raw"]))):
        problems.append("raw SensorFW step timestamp or count did not advance")

    seconds = battery.get("sampled_seconds", 0)
    if engineering_4h:
        if not SHORT_ENGINEERING_MIN_SECONDS <= seconds <= SHORT_ENGINEERING_MAX_SECONDS:
            problems.append("4-hour engineering gate requires a 3-4 hour unplugged interval")
    elif seconds < STEPS_ONLY_MIN_SECONDS:
        problems.append("need at least 48 hours between recorded unplugged gauge samples")
    if battery.get("status") != "estimate_only" or battery.get("first_unplugged_percent") == 100:
        problems.append("need positive battery depletion starting below 100%")
    if any(abs(battery.get(key, STEPS_BOUNDARY_GAP_SECONDS + 1)) > STEPS_BOUNDARY_GAP_SECONDS
           for key in ("start_capture_to_first_sample_seconds", "last_sample_to_reconnect_seconds",
                       "end_capture_minus_reconnect_seconds")):
        problems.append("need battery samples within five minutes of the measurement boundaries")
    if (battery.get("interior_screen_on_samples") != 0
            or battery.get("all_unplugged_samples_in_week") is not True
            or battery.get("all_unplugged_samples_without_workout") is not True):
        problems.append("unplugged history has missing or incompatible workload evidence")
    residency = report["apss_xo_off_percent"]
    if residency is None or residency < APSS_XO_OFF_TARGET_PERCENT:
        problems.append("APSS XO-off residency does not establish at least 97%")

    result = {
        "status": "incomplete_evidence",
        "issues": problems,
        "target_percentage_points_per_hour": float(STEPS_ONLY_TARGET),
        "hardware_counter_delta": delta_steps,
        "installed_runtime_matches": start_payloads is not None and start_payloads == end_payloads,
        "hr_sampling_mode": "ten_minute_burst" if ten_minute_hr else "disabled",
        "fresh_hr_sample_observed": hr_valid_sample_observed,
        "hr_valid_rate_qualified": False,
        "engineering_4h": engineering_4h,
        "optional_subsystems": {"start": start["optional_subsystems"], "end": end["optional_subsystems"]},
        "electrical_collapse_verified": False,
        "evidence_scope": "two boundaries and recorded history, not continuous workload verification",
    }
    if not problems:
        drop = battery["drop_percentage_points"]
        lower = Decimal(max(0, drop - 1)) * 3600 / seconds
        upper = Decimal(drop + 1) * 3600 / seconds
        result["gauge_resolution_only_pp_per_hour"] = [round(float(lower), 4), round(float(upper), 4)]
        if ten_minute_hr:
            result["status"] = "incomplete_evidence"
            result["battery_only_status"] = (
                "within_target_for_this_window" if upper <= STEPS_ONLY_TARGET
                else "above_target_for_this_window" if lower > STEPS_ONLY_TARGET
                else "unresolved_at_gauge_resolution"
            )
            result["issues"].append(
                "90-95% 10-minute HR validity requires complete sample history")
            if engineering_4h:
                result["status"] = "engineering_estimate_only"
        elif upper <= STEPS_ONLY_TARGET:
            result["status"] = "within_target_for_this_window"
        elif lower > STEPS_ONLY_TARGET:
            result["status"] = "above_target_for_this_window"
        else:
            result["status"] = "unresolved_at_gauge_resolution"
    return result


def top_changes(groups, group, suffix=""):
    changes = groups.get(group, {}).get("positive_deltas", {})
    return dict(islice(((key, value) for key, value in changes.items() if key.endswith(suffix)), 5))


def compare(before, after):
    if (before.product, before.serial, before.boot) != (after.product, after.serial, after.boot):
        raise ValueError("boundary captures must be from the same watch and boot")
    seconds = after.uptime - before.uptime
    if seconds <= 0:
        raise ValueError("end capture must follow the start in device uptime")
    changed_artifacts = sorted(
        name for name in before.artifacts.keys() & after.artifacts.keys()
        if before.artifacts[name] != after.artifacts[name]
    )
    if changed_artifacts:
        raise ValueError(f"boundary captures have different image artifacts: {', '.join(changed_artifacts)}")
    start, end = counters(before), counters(after)
    groups = {
        name: delta(start.get(name, {}), end.get(name, {}))
        for name in sorted(start.keys() | end.keys())
    }
    battery = battery_window(before, after, seconds)
    powerd = {"start": summarize_powerd(before), "end": summarize_powerd(after)}
    apss_off = apss_xo_off_percent(before, after, start, end)
    scope = measurement_scope(before, after, battery, powerd)
    return {
        "measurement": "boundary_diagnostics_not_endurance_proof",
        "device": {"product": before.product, "serial": before.serial, "boot_id": before.boot},
        "elapsed_device_uptime_seconds": float(seconds),
        "linux_capture_seconds": [before.capture_seconds, after.capture_seconds],
        "image_hashes": [before.artifacts, after.artifacts],
        "apss_xo_off_percent": apss_off,
        "evidence_scope": scope,
        "battery": battery,
        "powerd": powerd,
        "suspend_attribution": suspend_failure_interval(
            after, start, end, battery, apss_off,
            scope["capture_boundaries"]["start"],
            scope["capture_boundaries"]["end"],
        ),
        "top_deltas": {
            "prevent_suspend_ms": top_changes(groups, "wake_sources", "/prevent_suspend_time_ms"),
            "wakeup_count": top_changes(groups, "wake_sources", "/wakeup_count"),
            "process_cpu_ticks": top_changes(groups, "process_cpu_ticks"),
            "irq_count": top_changes(groups, "interrupts"),
            "storage_sectors_written": top_changes(groups, "disk", "/sectors_written"),
        },
        "unavailable_counter_groups": [
            name for name in EXPECTED_COUNTERS if not groups.get(name, {}).get("matched")
        ],
        "counters": groups,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--steps-only", action="store_true",
                       help="assess a steps-only Week window against the 0.1 pp/h target")
    modes.add_argument("--steps-only-preflight", action="store_true",
                       help="check a single connected start capture before a steps-only run")
    modes.add_argument("--steps-ten-minute-hr", action="store_true",
                       help="assess a detached Week window with steps and 10-minute HR")
    modes.add_argument("--steps-ten-minute-hr-preflight", action="store_true",
                       help="check one start capture with steps and 10-minute HR enabled")
    parser.add_argument(
        "--engineering-4h", action="store_true",
        help="label a 3-4 hour HR+steps interval as an extrapolated engineering estimate")
    parser.add_argument("start", type=Path)
    parser.add_argument("end", type=Path, nargs="?")
    args = parser.parse_args()
    preflight = args.steps_only_preflight or args.steps_ten_minute_hr_preflight
    if args.engineering_4h and not args.steps_ten_minute_hr:
        parser.error("--engineering-4h requires --steps-ten-minute-hr")
    if preflight == (args.end is not None):
        parser.error("--steps-only-preflight requires one capture; comparison requires two")
    try:
        start = Capture(args.start)
        if preflight:
            result = steps_only_preflight(
                start, ten_minute_hr=args.steps_ten_minute_hr_preflight)
        else:
            end = Capture(args.end)
            result = compare(start, end)
            if args.steps_only:
                result["steps_only_candidate"] = steps_only_candidate(
                    start, end, result)
            elif args.steps_ten_minute_hr:
                result["steps_ten_minute_hr_candidate"] = steps_only_candidate(
                    start, end, result, ten_minute_hr=True,
                    engineering_4h=args.engineering_4h)
    except (OSError, ValueError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")
    print(json.dumps(result, indent=2))
    if preflight and result["status"] != "ready_at_capture":
        parser.exit(1)


if __name__ == "__main__":
    main()
