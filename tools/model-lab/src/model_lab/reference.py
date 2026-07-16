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

from model_lab.router_fixtures import prepare_router_fixtures
from model_lab.router_calibration import calibrate_reference, fit_scale
from model_lab.router_projection import (
    export_projection_resource,
    fit_mlp_head,
    load_projection_resource,
    project_route_score,
)


YAMNET_SINGING_EVIDENCE_INDICES = (
    24,   # Singing
    25,   # Choir
    26,   # Yodeling
    27,   # Chant
    28,   # Mantra
    29,   # Child singing
    30,   # Synthetic singing
    233,  # Opera
    249,  # Vocal music
    250,  # A capella
    266,  # Lullaby
)


def yamnet_route_score(values: np.ndarray[Any, np.dtype[np.float32]]) -> dict[str, float]:
    if values.size != 521:
        raise ValueError(f"YAMNet requires 521 class scores, received {values.size}")
    return {
        "speech": float(values[0]),
        "singing": max(float(values[index]) for index in YAMNET_SINGING_EVIDENCE_INDICES),
        "humming": float(values[32]),
        "music": float(values[132]),
    }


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
    if manifest.get("router"):
        models.append(manifest["router"])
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
        conversion = candidate.get("conversion")
        if conversion and conversion.get("kind") == "yamnet_coreml":
            from model_lab.yamnet_conversion import convert_yamnet

            convert_yamnet(
                source=candidate_output,
                weights=candidate_output / conversion["weights"],
                output=candidate_output / conversion["output"],
            )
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


def _router_fixture_cases(
    fixtures: dict[str, Any],
    repository: Path,
    case_set: str,
) -> list[dict[str, Any]]:
    qualification = fixtures.get("router_qualification")
    if not isinstance(qualification, dict):
        if case_set != "qualification":
            raise ValueError("fixture manifest does not define a calibration case set")
        return fixtures["cases"]
    index_name = qualification.get("index")
    if not isinstance(index_name, str) or not index_name:
        raise ValueError("router qualification index is invalid")
    index_path = repository / index_name
    if not index_path.exists():
        raise ValueError(
            f"router qualification index is not prepared: {index_path}; "
            "run model-lab router-fixtures"
        )
    index = json.loads(index_path.read_text(encoding="utf-8"))
    if (
        index.get("schema_version") != 1
        or index.get("annotation_version") != qualification.get("annotation_version")
        or not isinstance(index.get("cases"), list)
    ):
        raise ValueError("router qualification index is invalid")
    case_key = "cases" if case_set == "qualification" else "calibration_cases"
    cases = index.get(case_key)
    if not isinstance(cases, list) or not cases:
        raise ValueError(f"router fixture index does not define {case_set} cases")
    for fixture in cases:
        source_name = fixture.get("vocal_candidate")
        expected_sha256 = fixture.get("sha256")
        if (
            not isinstance(source_name, str)
            or not isinstance(expected_sha256, str)
            or _sha256(repository / source_name) != expected_sha256
        ):
            raise ValueError(f"router fixture is missing or invalid: {fixture.get('id')}")
    return cases


def yamnet_reference(
    fixtures_path: Path,
    models: Path,
    output: Path,
    case_set: str,
) -> int:
    from model_lab.yamnet_conversion import load_tensorflow_yamnet

    fixtures_path = fixtures_path.resolve()
    repository = fixtures_path.parents[2]
    fixtures = json.loads(fixtures_path.read_text(encoding="utf-8"))
    model_manifest = _load_manifest(repository / "Models/manifest.json")
    router = model_manifest.get("router")
    if not isinstance(router, dict):
        raise ValueError("model manifest does not define a router model")
    _validate_candidate(router)
    model_directory = models.resolve() / router["identifier"]
    for artifact in router["artifacts"]:
        artifact_path = model_directory / artifact["filename"]
        if not artifact_path.exists() or _sha256(artifact_path) != artifact["sha256"]:
            raise ValueError(f"router artifact is missing or invalid: {artifact['filename']}")
    route_projection = router.get("route_projection")
    if not isinstance(route_projection, dict):
        raise ValueError("router model does not define a route projection")
    projection_metadata = repository / route_projection["metadata"]["path"]
    projection_weights = repository / route_projection["weights"]["path"]
    if _sha256(projection_metadata) != route_projection["metadata"]["sha256"]:
        raise ValueError("router projection metadata checksum does not match")
    if _sha256(projection_weights) != route_projection["weights"]["sha256"]:
        raise ValueError("router projection weights checksum does not match")
    projection = load_projection_resource(projection_metadata)

    tensorflow_model = load_tensorflow_yamnet(
        model_directory,
        model_directory / router["conversion"]["weights"],
    )
    cases: list[dict[str, Any]] = []
    window_size = 15_360
    hop_size = 7_680
    router_cases = _router_fixture_cases(fixtures, repository, case_set)
    for fixture in router_cases:
        if fixture.get("route_kind") not in {"dialogue", "singing", "non_vocal"}:
            raise ValueError(f"{fixture['id']} does not define a supported route_kind")
        source_name = fixture.get("vocal_candidate") or fixture.get("dialogue_reference")
        if not source_name:
            raise ValueError(f"{fixture['id']} does not define a vocal reference")
        samples = _decode_mono_16k(repository / source_name)
        windows: list[dict[str, Any]] = []
        for offset in range(0, samples.size, hop_size):
            waveform = np.zeros(window_size, dtype=np.float32)
            available = min(window_size, samples.size - offset)
            waveform[:available] = samples[offset : offset + available]
            scores, embeddings, _ = tensorflow_model(
                waveform,
                training=False,
            )
            values = np.asarray(scores[0], dtype=np.float32)
            embedding = np.asarray(embeddings[0], dtype=np.float32)
            windows.append({
                "sample_offset": offset,
                "top_class_index": int(np.argmax(values)),
                **project_route_score(values, projection, embedding),
            })
        cases.append({
            "id": fixture["id"],
            "source": source_name,
            "route_kind": fixture["route_kind"],
            "duration_seconds": fixture["duration_seconds"],
            "windows": windows,
        })

    payload = {
        "schema_version": 1,
        "case_set": case_set,
        "model": {
            "identifier": router["identifier"],
            "path": str(
                (model_directory / router["conversion"]["output"])
                .relative_to(repository)
            ),
            "weights_sha256": router["artifacts"][0]["sha256"],
            "route_projection_sha256": route_projection["weights"]["sha256"],
        },
        "sample_rate": 16_000,
        "window_samples": window_size,
        "hop_samples": hop_size,
        "cases": cases,
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps({
        "output": str(output),
        "cases": len(cases),
        "windows": sum(len(case["windows"]) for case in cases),
    }, indent=2, sort_keys=True))
    return 0


def train_yamnet_router(
    fixtures_path: Path,
    models: Path,
    output: Path,
) -> int:
    from model_lab.yamnet_conversion import load_tensorflow_yamnet

    fixtures_path = fixtures_path.resolve()
    repository = fixtures_path.parents[2]
    fixtures = json.loads(fixtures_path.read_text(encoding="utf-8"))
    model_manifest = _load_manifest(repository / "Models/manifest.json")
    router = model_manifest.get("router")
    if not isinstance(router, dict):
        raise ValueError("model manifest does not define a router model")
    _validate_candidate(router)
    model_directory = models.resolve() / router["identifier"]
    for artifact in router["artifacts"]:
        artifact_path = model_directory / artifact["filename"]
        if not artifact_path.exists() or _sha256(artifact_path) != artifact["sha256"]:
            raise ValueError(f"router artifact is missing or invalid: {artifact['filename']}")

    router_cases = _router_fixture_cases(fixtures, repository, "calibration")
    training_group_by_id = {
        fixture["id"]: fixture.get("source", fixture["id"])
        for fixture in router_cases
    }
    window_size = 15_360
    hop_size = 7_680
    index_name = fixtures["router_qualification"]["index"]
    index_path = repository / index_name
    index_sha256 = _sha256(index_path)
    weights_sha256 = router["artifacts"][0]["sha256"]
    cache = output.with_name(f"{output.stem}-features.npz")
    cache_metadata_path = output.with_name(f"{output.stem}-features.json")
    cache_metadata: dict[str, Any] | None = None
    if cache.exists() and cache_metadata_path.exists():
        candidate = json.loads(cache_metadata_path.read_text(encoding="utf-8"))
        if (
            candidate.get("schema_version") == 1
            and candidate.get("feature_kind") == "yamnet_embedding"
            and candidate.get("training_fixture_index_sha256") == index_sha256
            and candidate.get("yamnet_weights_sha256") == weights_sha256
        ):
            cache_metadata = candidate

    if cache_metadata is not None:
        cached = np.load(cache)
        features = cached["features"]
        score_features = cached["scores"]
        label_values = cached["labels"]
        case_rows = cache_metadata["training_cases"]
    else:
        tensorflow_model = load_tensorflow_yamnet(
            model_directory,
            model_directory / router["conversion"]["weights"],
        )
        feature_rows: list[np.ndarray] = []
        score_rows: list[np.ndarray] = []
        labels: list[float] = []
        case_rows: list[dict[str, Any]] = []
        for fixture in router_cases:
            route_kind = fixture.get("route_kind")
            if route_kind not in {"dialogue", "singing"}:
                continue
            source_name = fixture.get("vocal_candidate") or fixture.get("dialogue_reference")
            if not source_name:
                raise ValueError(f"{fixture['id']} does not define a vocal reference")
            samples = _decode_mono_16k(repository / source_name)
            first_row = len(feature_rows)
            window_count = 0
            for offset in range(0, samples.size, hop_size):
                waveform = np.zeros(window_size, dtype=np.float32)
                available = min(window_size, samples.size - offset)
                waveform[:available] = samples[offset : offset + available]
                scores, embeddings, _ = tensorflow_model(waveform, training=False)
                score_rows.append(np.asarray(scores[0], dtype=np.float32))
                feature_rows.append(np.asarray(embeddings[0], dtype=np.float32))
                labels.append(1.0 if route_kind == "singing" else 0.0)
                window_count += 1
            case_rows.append({
                "id": fixture["id"],
                "route_kind": route_kind,
                "training_group": training_group_by_id[fixture["id"]],
                "duration_seconds": fixture["duration_seconds"],
                "first_row": first_row,
                "windows": window_count,
            })
        features = np.stack(feature_rows)
        score_features = np.stack(score_rows)
        label_values = np.asarray(labels, dtype=np.float32)
        output.parent.mkdir(parents=True, exist_ok=True)
        np.savez_compressed(
            cache,
            features=features,
            scores=score_features,
            labels=label_values,
        )
        cache_metadata = {
            "schema_version": 1,
            "feature_kind": "yamnet_embedding",
            "training_annotation_version": fixtures["router_qualification"]["annotation_version"],
            "training_fixture_index_sha256": index_sha256,
            "yamnet_weights_sha256": weights_sha256,
            "training_cases": case_rows,
        }
        cache_metadata_path.write_text(
            json.dumps(cache_metadata, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )

    sample_groups = np.empty(label_values.size, dtype=object)
    for case in case_rows:
        case["training_group"] = training_group_by_id[case["id"]]
        first_row = case["first_row"]
        sample_groups[first_row : first_row + case["windows"]] = case["training_group"]
    cache_metadata["training_cases"] = case_rows
    cache_metadata_path.write_text(
        json.dumps(cache_metadata, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )

    group_multipliers = fixtures["router_qualification"].get(
        "training_source_multipliers"
    )
    projection = fit_mlp_head(
        features,
        label_values,
        sample_groups=sample_groups if group_multipliers else None,
        group_multipliers=group_multipliers,
        feature_transform="identity",
    )
    projected_cases: list[dict[str, Any]] = []
    for case in case_rows:
        first_row = case["first_row"]
        windows = [
            {
                "sample_offset": index * hop_size,
                **project_route_score(
                    score_features[first_row + index],
                    projection,
                    features[first_row + index],
                ),
            }
            for index in range(case["windows"])
        ]
        projected_cases.append({
            "id": case["id"],
            "route_kind": case["route_kind"],
            "duration_seconds": case["duration_seconds"],
            "windows": windows,
        })
    accepted = True
    try:
        calibration: dict[str, Any] = fit_scale(projected_cases)
    except ValueError as error:
        accepted = False
        calibration = {
            "accepted": False,
            "error": str(error),
        }
    projection.update({
        "training_annotation_version": fixtures["router_qualification"]["annotation_version"],
        "training_fixture_index_sha256": index_sha256,
        "training_cases": case_rows,
        "yamnet_weights_sha256": weights_sha256,
        "calibration": calibration,
    })
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(projection, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps({
        "output": str(output),
        "examples": int(label_values.size),
        "features": len(projection["feature_indices"]),
        "training_balanced_accuracy": projection["training"]["balanced_accuracy"],
        "calibration": calibration,
    }, indent=2, sort_keys=True))
    return 0 if accepted else 2


def export_yamnet_router(projection_path: Path, weights: Path, metadata: Path) -> int:
    projection = json.loads(projection_path.read_text(encoding="utf-8"))
    metrics = projection.get("calibration", {}).get("metrics", {})
    if metrics.get("accepted") is not True:
        raise ValueError("only an accepted router projection can be exported")
    export_projection_resource(projection, weights, metadata)
    print(json.dumps({
        "metadata": str(metadata),
        "metadata_sha256": _sha256(metadata),
        "weights": str(weights),
        "weights_sha256": _sha256(weights),
    }, indent=2, sort_keys=True))
    return 0


def main() -> None:
    parser = argparse.ArgumentParser(prog="model-lab")
    subparsers = parser.add_subparsers(dest="command", required=True)
    prepare_parser = subparsers.add_parser("prepare")
    prepare_parser.add_argument("--manifest", type=Path, required=True)
    prepare_parser.add_argument("--output", type=Path, required=True)
    vad_parser = subparsers.add_parser("vad-reference")
    vad_parser.add_argument("--fixtures", type=Path, required=True)
    vad_parser.add_argument("--output", type=Path, required=True)
    yamnet_parser = subparsers.add_parser("yamnet-reference")
    yamnet_parser.add_argument("--fixtures", type=Path, required=True)
    yamnet_parser.add_argument("--models", type=Path, required=True)
    yamnet_parser.add_argument("--output", type=Path, required=True)
    yamnet_parser.add_argument(
        "--case-set",
        choices=("calibration", "qualification"),
        default="qualification",
    )
    router_fixtures_parser = subparsers.add_parser("router-fixtures")
    router_fixtures_parser.add_argument("--fixtures", type=Path, required=True)
    router_fixtures_parser.add_argument("--output", type=Path, required=True)
    calibration_parser = subparsers.add_parser("yamnet-calibrate")
    calibration_parser.add_argument("--reference", type=Path, required=True)
    calibration_parser.add_argument("--output", type=Path, required=True)
    training_parser = subparsers.add_parser("yamnet-train-router")
    training_parser.add_argument("--fixtures", type=Path, required=True)
    training_parser.add_argument("--models", type=Path, required=True)
    training_parser.add_argument("--output", type=Path, required=True)
    export_parser = subparsers.add_parser("yamnet-export-router")
    export_parser.add_argument("--projection", type=Path, required=True)
    export_parser.add_argument("--weights", type=Path, required=True)
    export_parser.add_argument("--metadata", type=Path, required=True)
    arguments = parser.parse_args()
    if arguments.command == "prepare":
        sys.exit(prepare(arguments.manifest, arguments.output))
    if arguments.command == "vad-reference":
        sys.exit(vad_reference(arguments.fixtures, arguments.output))
    if arguments.command == "yamnet-reference":
        sys.exit(yamnet_reference(
            arguments.fixtures,
            arguments.models,
            arguments.output,
            arguments.case_set,
        ))
    if arguments.command == "router-fixtures":
        sys.exit(prepare_router_fixtures(arguments.fixtures, arguments.output))
    if arguments.command == "yamnet-calibrate":
        sys.exit(calibrate_reference(arguments.reference, arguments.output))
    if arguments.command == "yamnet-train-router":
        sys.exit(train_yamnet_router(
            arguments.fixtures,
            arguments.models,
            arguments.output,
        ))
    if arguments.command == "yamnet-export-router":
        sys.exit(export_yamnet_router(
            arguments.projection,
            arguments.weights,
            arguments.metadata,
        ))


if __name__ == "__main__":
    main()
