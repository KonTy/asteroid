#!/usr/bin/env python3
"""Evaluate a detached battery window from a retained preparation manifest."""

import argparse
import importlib.util
import json
import re
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace

SCRIPT_DIR = Path(__file__).resolve().parent
COMPARE_PATH = SCRIPT_DIR / "compare-beluga-power-state.py"
SPEC = importlib.util.spec_from_file_location("bolide_power_compare", COMPARE_PATH)
COMPARE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(COMPARE)

REQUIRED = (
    "boot_id",
    "source_battery_percent",
    "source_device_uptime_seconds",
    "raw_sensorfw_step_timestamp",
    "raw_sensorfw_step_count",
    "committed_step_baseline",
    "powerd_payload_sha256",
    "step_plugin_payload_sha256",
)


def parse_manifest(path):
    values = {}
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        key, separator, value = line.partition("=")
        if not separator or not key or key in values:
            raise ValueError(f"{path}: malformed or duplicate manifest line")
        values[key] = value
    missing = [key for key in REQUIRED if key not in values]
    if missing:
        raise ValueError(f"{path}: missing fields: {', '.join(missing)}")
    return values


def integer(values, name):
    text = values[name]
    if not text.isdigit():
        raise ValueError(f"manifest field {name} is not an integer")
    return int(text)


def decimal(values, name):
    try:
        return Decimal(values[name])
    except Exception as error:
        raise ValueError(f"manifest field {name} is not numeric") from error


def runtime_payload(path, end):
    payloads = end.powerd.get("runtime-payload-sha256", "").splitlines()
    for line in payloads:
        digest, separator, candidate = line.partition("  ")
        if separator and candidate == path:
            return digest
    return None


def battery_history_window(before, end, elapsed_seconds):
    history = end.dbus("GetBatteryHistory")
    history_epoch = COMPARE.uint(
        end.powerd.get("history-read-epoch-seconds", ""))
    if history is None or history_epoch is None:
        return None, "end capture has no battery history"
    if history_epoch < end.epoch:
        return None, "battery history precedes the end capture clock"
    if abs((end.epoch - before.epoch) - elapsed_seconds) > 5:
        return None, "device clock changed relative to uptime"
    rows = []
    for row in history:
        if not isinstance(row, dict) or type(row.get("timestamp")) is not int:
            raise ValueError(f"{end.directory}: invalid battery history timestamp")
        if before.epoch <= row["timestamp"] <= history_epoch:
            if (type(row.get("level")) is not int
                    or not 0 <= row["level"] <= 100
                    or type(row.get("charging")) is not bool
                    or type(row.get("charger_connected")) is not bool):
                return None, "missing or invalid battery/charger fields"
            if rows and row["timestamp"] < rows[-1]["timestamp"]:
                return None, "battery timestamps are out of order"
            rows.append(row)
    return rows, ""


def summarize_unplugged_run(samples, reconnect, first_epoch):
    if not samples:
        return None
    first, last = samples[0], samples[-1]
    sampled_seconds = last["timestamp"] - first["timestamp"]
    drop = first["level"] - last["level"]
    result = {
        "status": "estimate_only" if sampled_seconds > 0 and drop > 0
                  else "not_estimable",
        "first_unplugged_percent": first["level"],
        "last_unplugged_percent": last["level"],
        "first_unplugged_epoch": first["timestamp"],
        "last_unplugged_epoch": last["timestamp"],
        "reconnect_epoch": reconnect["timestamp"] if reconnect else None,
        "sampled_seconds": sampled_seconds,
        "start_capture_to_first_sample_seconds":
            first["timestamp"] - first_epoch,
        "last_sample_to_reconnect_seconds": (
            reconnect["timestamp"] - last["timestamp"]
            if reconnect else None),
        "screen_on_samples": (
            sum(row["screen_on"] for row in samples)
            if all(type(row.get("screen_on")) is bool for row in samples)
            else None),
        "sample_profiles": sorted({
            row["profile"] for row in samples
            if isinstance(row.get("profile"), str) and row["profile"]
        }),
        "all_unplugged_samples_in_week": all(
            row.get("profile") == "week" for row in samples),
        "all_unplugged_samples_without_workout": all(
            row.get("workout_active") is False for row in samples),
        "drop_percentage_points": drop,
        "samples": len(samples),
    }
    if sampled_seconds > 0:
        result["one_gauge_point_per_hour"] = round(
            3600 / sampled_seconds, 4)
    if sampled_seconds > 0 and drop > 0:
        result["percentage_points_per_hour"] = round(
            drop * 3600 / sampled_seconds, 4)
    else:
        result["reason"] = (
            "no positive gauge drop between distinct unplugged samples")
    return result


def diagnostic_battery_window(before, end, elapsed_seconds):
    rows, reason = battery_history_window(before, end, elapsed_seconds)
    if rows is None:
        return {"status": "unavailable", "reason": reason}, None

    runs = []
    detached = []
    for row in rows:
        if row["charger_connected"] or row["charging"]:
            if detached:
                runs.append((detached, row))
                detached = []
        else:
            detached.append(row)
    if detached:
        runs.append((detached, None))
    if not runs:
        return {
            "status": "unavailable",
            "reason": "no unplugged battery samples in the retained interval",
        }, None

    summaries = [
        summarize_unplugged_run(samples, reconnect, before.epoch)
        for samples, reconnect in runs
    ]
    summaries = [summary for summary in summaries if summary is not None]
    best_index = max(
        range(len(summaries)),
        key=lambda index: summaries[index]["sampled_seconds"])
    period_snapshots = [dict(summary) for summary in summaries]
    best = dict(period_snapshots[best_index])
    best["detached_period_count"] = len(summaries)
    best["detached_periods"] = period_snapshots
    best["protocol_valid"] = (
        len(summaries) == 1 and
        summaries[0].get("reconnect_epoch") is not None
    )
    best["excluded_boundary_periods"] = [
        summary for index, summary in enumerate(period_snapshots)
        if index != best_index
    ]
    return best, summaries


def evaluate(manifest_path, end_path):
    manifest = parse_manifest(manifest_path)
    end = COMPARE.Capture(end_path)
    if manifest["boot_id"] != end.boot:
        raise ValueError("manifest and end capture are from different boots")

    source_uptime = decimal(manifest, "source_device_uptime_seconds")
    elapsed = Decimal(str(end.uptime)) - source_uptime
    if elapsed <= 0:
        raise ValueError("end capture did not follow the retained start uptime")

    boot_epoch = Decimal(end.epoch) - Decimal(str(end.uptime))
    start_epoch = int(boot_epoch + source_uptime)
    strict_battery = COMPARE.battery_window(
        SimpleNamespace(epoch=start_epoch), end, float(elapsed))
    battery, detached_periods = diagnostic_battery_window(
        SimpleNamespace(epoch=start_epoch), end, float(elapsed))

    problems = []
    if strict_battery.get("status") not in {"estimate_only", "not_estimable"}:
        problems.append("end battery history does not prove one detached reconnect")
    if battery.get("protocol_valid") is not True:
        problems.append(
            "prescribed end sequence is invalid: "
            f"{battery.get('detached_period_count', 0)} unplugged periods")
    seconds = battery.get("sampled_seconds")
    if type(seconds) is not int:
        problems.append("detached sampled duration is unavailable")
    elif not (
            COMPARE.SHORT_ENGINEERING_MIN_SECONDS
            <= seconds
            <= COMPARE.SHORT_ENGINEERING_MAX_SECONDS):
        problems.append("detached battery samples are not a 3-4 hour interval")
    if battery.get("first_unplugged_percent") != integer(
            manifest, "source_battery_percent"):
        problems.append(
            "first unplugged gauge does not match retained below-full preparation")
    if battery.get("start_capture_to_first_sample_seconds", 301) > 300:
        problems.append("first unplugged sample is more than five minutes after start")
    if (runtime_payload(
            "/usr/bin/bolide-powerd", end) != manifest["powerd_payload_sha256"]):
        problems.append("installed powerd changed after the retained start")
    if (runtime_payload(
            "/usr/lib/sensord-qt5/libstepcountersensor-qt5.so", end)
            != manifest["step_plugin_payload_sha256"]):
        problems.append("installed SensorFW step channel changed after the retained start")
    if manifest["raw_sensorfw_step_timestamp"] != "0" or manifest[
            "raw_sensorfw_step_count"] != "0":
        problems.append("retained raw step baseline is not the expected invalid 0/0 state")

    protocol = {
        "valid": battery.get("protocol_valid") is True,
        "status": (
            "valid_single_detached_reconnect"
            if battery.get("protocol_valid") is True
            else "invalid_multiple_boundary_actions"),
        "detached_period_count": battery.get("detached_period_count", 0),
        "accepted_for_qualification": False,
    }
    counters = COMPARE.counters(end)
    rpm = counters.get("rpm", {})
    powerd = end.dbus("GetSensorDiagnostics") or {}
    health = COMPARE.object_field(powerd, "health")
    raw_step = end.powerd.get("raw-step-counter", "")
    raw_step_match = re.fullmatch(
        r"\(tu\)[ \t]+([0-9]+)[ \t]+([0-9]+)", raw_step)
    raw_step_timestamp = (
        int(raw_step_match.group(1)) if raw_step_match else None)
    raw_step_count = (
        int(raw_step_match.group(2)) if raw_step_match else None)
    result = {
        "measurement":
            "retained_manifest_diagnostic_estimate_nonqualifying",
        "device": {"serial": "231aef53", "boot_id": end.boot},
        "start": {
            "epoch_seconds": start_epoch,
            "device_uptime_seconds": float(source_uptime),
            "battery_percent": integer(manifest, "source_battery_percent"),
            "raw_step_timestamp": integer(
                manifest, "raw_sensorfw_step_timestamp"),
            "raw_step_count": integer(
                manifest, "raw_sensorfw_step_count"),
            "committed_step_baseline": integer(
                manifest, "committed_step_baseline"),
        },
        "elapsed_device_uptime_seconds": float(elapsed),
        "protocol": protocol,
        "battery": battery,
        "strict_battery": strict_battery,
        "status": (
            "engineering_estimate_only"
            if protocol["valid"] and not problems and
               battery.get("status") == "estimate_only"
            else "diagnostic_estimate_only_nonqualifying"
            if detached_periods and battery.get("status") == "estimate_only"
            else "incomplete_evidence"
        ),
        "issues": problems,
        "battery_only_status": (
            "estimate_ready"
            if protocol["valid"] and
               battery.get("status") == "estimate_only"
            else "diagnostic_estimate_ready"
            if battery.get("status") == "estimate_only"
            else "not_estimable"),
        "apss": {
            "status": "end_snapshot_only_no_retained_start_delta",
            "xo_accumulated_duration":
                rpm.get("APSS/xo_accumulated_duration"),
            "xo_count": rpm.get("APSS/xo_count"),
            "xo_off_percent": None,
        },
        "suspend": {
            "status": "end_snapshot_only_no_retained_start_delta",
            "counters": counters.get("suspend", {}),
        },
        "end_health": {
            "hr_sampling_mode": health.get("hr_sampling_mode"),
            "hr_burst_active": health.get("hr_burst_active"),
            "hr_misses": health.get("hr_misses"),
            "hr_duplicates_rejected":
                health.get("hr_duplicates_rejected"),
            "last_hr_source_ts_ms": health.get("last_hr_source_ts_ms"),
            "last_hr_quality": health.get("last_hr_quality"),
            "step_fault": health.get("step_fault"),
            "last_step_counter": health.get("last_step_counter"),
            "last_step_source_ts_ms":
                health.get("last_step_source_ts_ms"),
            "raw_step_timestamp": raw_step_timestamp,
            "raw_step_count": raw_step_count,
            "step_state_dirty": health.get("step_state_dirty"),
        },
        "end_runtime_identity": {
            "powerd_matches": runtime_payload(
                "/usr/bin/bolide-powerd", end)
                == manifest["powerd_payload_sha256"],
            "sensorfw_plugin_matches": runtime_payload(
                "/usr/lib/sensord-qt5/libstepcountersensor-qt5.so", end)
                == manifest["step_plugin_payload_sha256"],
        },
        "step_continuity_qualified": False,
        "hr_valid_rate_qualified": False,
        "acceptance": False,
    }
    if battery.get("percentage_points_per_hour") is not None:
        result["linear_extrapolated_pp_per_hour_nonproof"] = battery[
            "percentage_points_per_hour"]
    if (battery.get("percentage_points_per_hour") is not None
            and battery.get("sampled_seconds", 0) > 0):
        lower = Decimal(max(0, battery["drop_percentage_points"] - 1))
        upper = Decimal(battery["drop_percentage_points"] + 1)
        sampled = Decimal(battery["sampled_seconds"])
        result["gauge_resolution_only_pp_per_hour"] = [
            round(float(lower * 3600 / sampled), 4),
            round(float(upper * 3600 / sampled), 4),
        ]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("end", type=Path)
    args = parser.parse_args()
    try:
        result = evaluate(args.manifest, args.end)
    except (OSError, ValueError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
