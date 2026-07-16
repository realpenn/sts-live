from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any

import numpy as np
import onnxruntime as ort


def _load_manifest(path: Path) -> dict[str, Any]:
    payload = json.loads(path.read_text(encoding="utf-8"))
    if payload.get("schema_version") != 1 or not isinstance(payload.get("candidates"), list):
        raise ValueError("unsupported model manifest")
    return payload


def _validate_candidate(candidate: dict[str, Any]) -> None:
    for field in ("identifier", "architecture", "runtime", "status", "implementation"):
        if not candidate.get(field):
            raise ValueError(f"candidate is missing {field}")
    implementation = candidate["implementation"]
    for field in ("source_url", "revision", "license"):
        if not implementation.get(field):
            raise ValueError(f"{candidate['identifier']} implementation is missing {field}")
    if candidate["status"] == "blocked" and not candidate.get("blocker"):
        raise ValueError(f"{candidate['identifier']} is blocked without a blocker")
    for artifact in candidate.get("artifacts", []):
        for field in ("filename", "source_url", "version", "sha256", "license"):
            if not artifact.get(field):
                raise ValueError(f"{candidate['identifier']} artifact is missing {field}")
        digest = artifact["sha256"]
        if len(digest) != 64 or any(character not in "0123456789abcdef" for character in digest):
            raise ValueError(f"{candidate['identifier']} has invalid SHA-256")


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _download(artifact: dict[str, Any], destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        digest = _sha256(destination)
        if digest == artifact["sha256"]:
            return
    temporary = destination.with_suffix(destination.suffix + ".tmp")
    with urllib.request.urlopen(artifact["source_url"]) as response, temporary.open("wb") as output:
        shutil.copyfileobj(response, output)
    digest = _sha256(temporary)
    if digest != artifact["sha256"]:
        temporary.unlink(missing_ok=True)
        raise ValueError(f"checksum mismatch for {artifact['filename']}")
    temporary.replace(destination)


def prepare(manifest_path: Path, output: Path) -> int:
    manifest = _load_manifest(manifest_path)
    summary: list[dict[str, str]] = []
    models = list(manifest["candidates"])
    if manifest.get("vad"):
        models.append(manifest["vad"])
    for candidate in models:
        _validate_candidate(candidate)
        if candidate["status"] != "ready":
            summary.append({
                "identifier": candidate["identifier"],
                "status": "blocked",
                "reason": candidate["blocker"],
            })
            continue
        candidate_output = output / candidate["identifier"]
        for artifact in candidate.get("artifacts", []):
            _download(artifact, candidate_output / artifact["filename"])
        summary.append({"identifier": candidate["identifier"], "status": "prepared"})
    print(json.dumps({"schema_version": 1, "candidates": summary}, indent=2, sort_keys=True))
    return 0 if any(item["status"] == "prepared" for item in summary) else 2


def _decode_mono_16k(path: Path) -> np.ndarray[Any, np.dtype[np.float32]]:
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise ValueError("ffmpeg is required for VAD reference generation")
    completed = subprocess.run(
        [
            ffmpeg,
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-i",
            str(path),
            "-vn",
            "-sn",
            "-dn",
            "-f",
            "f32le",
            "-acodec",
            "pcm_f32le",
            "-ar",
            "16000",
            "-ac",
            "1",
            "pipe:1",
        ],
        check=False,
        capture_output=True,
    )
    if completed.returncode != 0:
        message = completed.stderr.decode("utf-8", errors="replace").strip()
        raise ValueError(f"ffmpeg could not decode {path}: {message}")
    return np.frombuffer(completed.stdout, dtype="<f4").copy()


def _post_process(probabilities: list[float], frame_seconds: float) -> list[dict[str, float]]:
    start_streak = 0
    start_candidate: int | None = None
    active_start: int | None = None
    end_streak = 0
    segments: list[dict[str, float]] = []
    for frame_index, probability in enumerate(probabilities):
        if active_start is None:
            if probability >= 0.60:
                if start_streak == 0:
                    start_candidate = frame_index
                start_streak += 1
                if start_streak >= 3:
                    active_start = start_candidate if start_candidate is not None else frame_index
                    start_streak = 0
                    start_candidate = None
            else:
                start_streak = 0
                start_candidate = None
            continue

        if probability <= 0.35:
            end_streak += 1
        else:
            end_streak = 0
        if end_streak < 8:
            continue
        first_low_frame = frame_index - 8 + 1
        segments.append({
            "start": max(0.0, active_start * frame_seconds - 0.120),
            "end": max(active_start, first_low_frame) * frame_seconds + 0.120,
        })
        active_start = None
        end_streak = 0
        start_streak = 0
        start_candidate = None

    if active_start is not None and probabilities:
        segments.append({
            "start": max(0.0, active_start * frame_seconds - 0.120),
            "end": len(probabilities) * frame_seconds + 0.120,
        })

    merged: list[dict[str, float]] = []
    for segment in segments:
        if merged and segment["start"] - merged[-1]["end"] <= 0.180:
            merged[-1]["end"] = max(merged[-1]["end"], segment["end"])
        else:
            merged.append(segment.copy())
    return merged


def _run_silero(
    session: ort.InferenceSession,
    samples: np.ndarray[Any, np.dtype[np.float32]],
) -> tuple[list[float], float]:
    frame_count = samples.size // 512
    state = np.zeros((2, 1, 128), dtype=np.float32)
    context = np.zeros(64, dtype=np.float32)
    sample_rate = np.asarray([16000], dtype=np.int64)
    probabilities: list[float] = []
    started = time.perf_counter()
    for frame_index in range(frame_count):
        frame = samples[frame_index * 512 : (frame_index + 1) * 512]
        model_input = np.concatenate((context, frame)).reshape(1, 576)
        probability, state = session.run(
            ["output", "stateN"],
            {"input": model_input, "state": state, "sr": sample_rate},
        )
        probabilities.append(float(probability.reshape(-1)[0]))
        context = frame[-64:].copy()
    elapsed = time.perf_counter() - started
    return probabilities, elapsed


def vad_reference(fixtures_path: Path, output: Path) -> int:
    fixtures_path = fixtures_path.resolve()
    repository = fixtures_path.parents[2]
    fixtures = json.loads(fixtures_path.read_text(encoding="utf-8"))
    if fixtures.get("schema_version") != 1 or not isinstance(fixtures.get("cases"), list):
        raise ValueError("unsupported audio fixture manifest")

    model_manifest = _load_manifest(repository / "Models/manifest.json")
    vad = model_manifest.get("vad")
    if not isinstance(vad, dict):
        raise ValueError("model manifest does not define a VAD model")
    _validate_candidate(vad)
    model_path = repository / ".artifacts/models" / vad["identifier"] / vad["artifacts"][0]["filename"]
    if not model_path.exists():
        raise ValueError(f"VAD model is not prepared: {model_path}")
    if _sha256(model_path) != vad["artifacts"][0]["sha256"]:
        raise ValueError("VAD model checksum does not match the manifest")

    session = ort.InferenceSession(
        str(model_path),
        sess_options=_session_options(),
        providers=["CPUExecutionProvider"],
    )
    cases: list[dict[str, Any]] = []
    total_audio_seconds = 0.0
    total_inference_seconds = 0.0
    frame_seconds = 512 / 16000
    for fixture in fixtures["cases"]:
        source = repository / fixture["dialogue_reference"]
        samples = _decode_mono_16k(source)
        probabilities, elapsed = _run_silero(session, samples)
        audio_seconds = len(probabilities) * frame_seconds
        total_audio_seconds += audio_seconds
        total_inference_seconds += elapsed
        cases.append({
            "id": fixture["id"],
            "source": fixture["dialogue_reference"],
            "sample_count": int(samples.size),
            "frame_count": len(probabilities),
            "probabilities": probabilities,
            "segments": _post_process(probabilities, frame_seconds),
        })

    payload = {
        "schema_version": 1,
        "model": {
            "identifier": vad["identifier"],
            "path": str(model_path.relative_to(repository)),
            "sha256": vad["artifacts"][0]["sha256"],
            "onnxruntime_version": ort.__version__,
        },
        "frame_samples": 512,
        "sample_rate": 16000,
        "cases": cases,
        "reference_realtime_factor": (
            total_inference_seconds / total_audio_seconds if total_audio_seconds else float("inf")
        ),
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps({
        "output": str(output),
        "cases": len(cases),
        "reference_realtime_factor": payload["reference_realtime_factor"],
    }, indent=2, sort_keys=True))
    return 0


def _session_options() -> ort.SessionOptions:
    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    options.inter_op_num_threads = 1
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    return options


def main() -> None:
    parser = argparse.ArgumentParser(prog="model-lab")
    subparsers = parser.add_subparsers(dest="command", required=True)
    prepare_parser = subparsers.add_parser("prepare")
    prepare_parser.add_argument("--manifest", type=Path, required=True)
    prepare_parser.add_argument("--output", type=Path, required=True)
    vad_parser = subparsers.add_parser("vad-reference")
    vad_parser.add_argument("--fixtures", type=Path, required=True)
    vad_parser.add_argument("--output", type=Path, required=True)
    arguments = parser.parse_args()
    if arguments.command == "prepare":
        sys.exit(prepare(arguments.manifest, arguments.output))
    if arguments.command == "vad-reference":
        sys.exit(vad_reference(arguments.fixtures, arguments.output))


if __name__ == "__main__":
    main()
