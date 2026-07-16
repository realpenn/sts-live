from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import sys
import urllib.request
from pathlib import Path
from typing import Any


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
    for candidate in manifest["candidates"]:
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


def main() -> None:
    parser = argparse.ArgumentParser(prog="model-lab")
    subparsers = parser.add_subparsers(dest="command", required=True)
    prepare_parser = subparsers.add_parser("prepare")
    prepare_parser.add_argument("--manifest", type=Path, required=True)
    prepare_parser.add_argument("--output", type=Path, required=True)
    arguments = parser.parse_args()
    if arguments.command == "prepare":
        sys.exit(prepare(arguments.manifest, arguments.output))


if __name__ == "__main__":
    main()
