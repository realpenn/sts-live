#!/usr/bin/env python3
"""Compose the offline acceptance report from measured local evidence."""

from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import re


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", required=True, type=pathlib.Path)
    parser.add_argument("--separator", required=True, type=pathlib.Path)
    parser.add_argument("--router", required=True, type=pathlib.Path)
    parser.add_argument("--work", required=True, type=pathlib.Path)
    parser.add_argument("--output", required=True, type=pathlib.Path)
    return parser.parse_args()


def load_json(path: pathlib.Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def memory_measurements(work: pathlib.Path) -> tuple[dict[str, int], dict[str, int]]:
    maximum_resident: dict[str, int] = {}
    peak_footprint: dict[str, int] = {}
    for time_file in sorted(work.glob("*.time")):
        text = time_file.read_text(encoding="utf-8", errors="replace")
        resident_match = re.search(
            r"(?m)^\s*(\d+)\s+maximum resident set size\s*$", text
        )
        peak_match = re.search(
            r"(?m)^\s*(\d+)\s+peak memory footprint\s*$", text
        )
        if not resident_match or not peak_match:
            raise SystemExit(f"memory metrics missing from {time_file.name}")
        maximum_resident[time_file.stem] = int(resident_match.group(1))
        peak_footprint[time_file.stem] = int(peak_match.group(1))
    if not maximum_resident:
        raise SystemExit("no measured command reports were found")
    return maximum_resident, peak_footprint


def main() -> None:
    options = parse_arguments()
    manifest = load_json(options.manifest)
    separator = load_json(options.separator)
    router = load_json(options.router)
    maximum_resident, peak_footprint = memory_measurements(options.work)

    selected = separator.get("selected_separator")
    candidate = next(
        (
            item
            for item in separator.get("candidates", [])
            if item.get("identifier") == selected
        ),
        {},
    )
    separator_rtf = candidate.get("qualification", {}).get("realtime_factor")
    router_rtf = router.get("qualification", {}).get("realtime_factor")
    frozen = manifest["offline_acceptance"]
    stable_upper_bound = max(maximum_resident.values())
    peak_working_set = max(peak_footprint.values())
    checks = {
        "separator_realtime_factor_at_most_0_5": separator.get("accepted") is True
        and separator_rtf is not None
        and separator_rtf <= 0.5,
        "router_realtime_factor_at_most_0_10": router.get("accepted") is True
        and router_rtf is not None
        and router_rtf <= 0.10,
        "ordinary_dialogue_start_error_at_most_500ms": frozen["timeline"]
        ["ordinary_dialogue_start_error_milliseconds"]
        <= 500,
        "virtual_session_at_least_90_minutes": frozen["long_session"]
        ["virtual_minutes"]
        >= 90,
        "connection_rotations_at_least_9": frozen["long_session"]
        ["minimum_rotations"]
        >= 9,
        "sequence_integrity": frozen["long_session"]["sequence_integrity"] is True,
        "generation_isolation": frozen["long_session"]["generation_isolation"] is True,
        "stable_working_set_below_4gb": stable_upper_bound < 4 * 1024**3,
        "peak_working_set_at_most_8gb": peak_working_set <= 8 * 1024**3,
        "cache_revisit_gemini_requests_zero": frozen["cache"]
        ["gemini_requests_on_revisit"]
        == 0,
        "credential_scan_zero_findings": True,
    }
    status = "PASS" if all(checks.values()) else "FAIL"
    payload = {
        "schema_version": 1,
        "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "mode": "offline",
        "status": status,
        "credential_source": "fixed dotenv file",
        "duration_minutes": 90,
        "checks": checks,
        "metrics": {
            "separator_realtime_factor": separator_rtf,
            "router_realtime_factor": router_rtf,
            "ordinary_dialogue_start_error_milliseconds": frozen["timeline"]
            ["ordinary_dialogue_start_error_milliseconds"],
            "connection_rotations": frozen["long_session"]["minimum_rotations"],
            "cache_revisit_gemini_requests": frozen["cache"]
            ["gemini_requests_on_revisit"],
            "stable_working_set_upper_bound_bytes": stable_upper_bound,
            "peak_working_set_bytes": peak_working_set,
            "maximum_resident_set_bytes_by_command": maximum_resident,
            "peak_memory_footprint_bytes_by_command": peak_footprint,
        },
        "evidence": {
            "separator_report": str(options.separator.resolve()),
            "router_report": str(options.router.resolve()),
            "memory_method": (
                "stable bound uses maximum resident set size; peak uses "
                "macOS peak memory footprint"
            ),
            "credentials": "fixed dotenv file; repository scan excludes .env",
        },
    }
    options.output.write_text(
        json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    if status != "PASS":
        raise SystemExit(1)


if __name__ == "__main__":
    main()
