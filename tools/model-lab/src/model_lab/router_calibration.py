from __future__ import annotations

import hashlib
import json
import math
from pathlib import Path
from typing import Any


def evaluate_scale(
    cases: list[dict[str, Any]],
    scale: float,
    singing_hangover_windows: int = 0,
) -> dict[str, float | bool]:
    if scale <= 0:
        raise ValueError("calibration scale must be positive")
    if singing_hangover_windows < 0:
        raise ValueError("singing hangover windows must not be negative")
    singing_seconds = 0.0
    singing_correct_seconds = 0.0
    singing_dialogue_seconds = 0.0
    dialogue_seconds = 0.0
    dialogue_correct_seconds = 0.0
    for fixture in cases:
        previous_vocal: float | None = None
        singing_hangover_remaining = 0
        for window in fixture["windows"]:
            vocal = min(max(window["singing"], window["humming"]) / scale, 1.0)
            singing = vocal >= 0.55 or (
                previous_vocal is not None
                and vocal >= 0.45
                and previous_vocal >= 0.45
            )
            if singing:
                actual = "singing"
                singing_hangover_remaining = singing_hangover_windows
            elif singing_hangover_remaining > 0:
                actual = "singing"
                singing_hangover_remaining -= 1
            elif window["speech"] >= 0.50 and vocal < 0.35:
                actual = "dialogue"
            else:
                actual = "uncertain"
            duration = min(
                0.48,
                max(0.0, fixture["duration_seconds"] - window["sample_offset"] / 16000),
            )
            expected = fixture["route_kind"]
            if expected == "singing":
                singing_seconds += duration
                if actual == "singing":
                    singing_correct_seconds += duration
                elif actual == "dialogue":
                    singing_dialogue_seconds += duration
            elif expected == "dialogue":
                dialogue_seconds += duration
                if actual == "dialogue":
                    dialogue_correct_seconds += duration
            previous_vocal = vocal

    singing_recall = singing_correct_seconds / singing_seconds if singing_seconds else 0.0
    singing_sent_as_dialogue_ratio = (
        singing_dialogue_seconds / singing_seconds if singing_seconds else 0.0
    )
    dialogue_recall = dialogue_correct_seconds / dialogue_seconds if dialogue_seconds else 0.0
    return {
        "singing_recall": singing_recall,
        "singing_sent_as_dialogue_ratio": singing_sent_as_dialogue_ratio,
        "dialogue_recall": dialogue_recall,
        "accepted": (
            singing_recall >= 0.95
            and singing_sent_as_dialogue_ratio <= 0.02
            and dialogue_recall >= 0.95
        ),
    }


def fit_scale(cases: list[dict[str, Any]]) -> dict[str, Any]:
    candidate_scales = [10 ** (-7 + index * 8 / 640) for index in range(641)]
    for singing_hangover_windows in range(5):
        accepted = [
            scale
            for scale in candidate_scales
            if evaluate_scale(
                cases,
                scale,
                singing_hangover_windows=singing_hangover_windows,
            )["accepted"]
        ]
        if accepted:
            minimum = min(accepted)
            maximum = max(accepted)
            scale = math.sqrt(minimum * maximum)
            return {
                "kind": "linear_clamp_with_minimum_hangover",
                "scale": scale,
                "singing_hangover_windows": singing_hangover_windows,
                "acceptable_scale_minimum": minimum,
                "acceptable_scale_maximum": maximum,
                "metrics": evaluate_scale(
                    cases,
                    scale,
                    singing_hangover_windows=singing_hangover_windows,
                ),
            }
    raise ValueError(
        "no monotonic YAMNet calibration with up to four hangover windows "
        "satisfies the written route thresholds"
    )


def calibrate_reference(reference: Path, output: Path) -> int:
    payload = json.loads(reference.read_text(encoding="utf-8"))
    if payload.get("schema_version") != 1 or payload.get("case_set") != "calibration":
        raise ValueError("YAMNet calibration requires a calibration reference")
    result = fit_scale(payload["cases"])
    result.update({
        "schema_version": 1,
        "reference": str(reference),
        "reference_sha256": hashlib.sha256(reference.read_bytes()).hexdigest(),
        "sample_rate": payload["sample_rate"],
        "window_samples": payload["window_samples"],
        "hop_samples": payload["hop_samples"],
    })
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0
