from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import tarfile
import urllib.parse
import urllib.request
import zipfile
from collections.abc import Callable, Iterable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, TypeVar


T = TypeVar("T")


def select_until_minimum(
    candidates: Iterable[T],
    duration_for: Callable[[T], float],
    minimum_seconds: float,
) -> tuple[list[T], float]:
    selected: list[T] = []
    total = 0.0
    for candidate in sorted(set(candidates)):
        selected.append(candidate)
        total += duration_for(candidate)
        if total >= minimum_seconds:
            return selected, total
    raise ValueError(f"source cannot satisfy minimum duration of {minimum_seconds} seconds")


def select_disjoint_groups(
    candidates: Iterable[T],
    duration_for: Callable[[T], float],
    calibration_seconds: float,
    qualification_seconds: float,
) -> tuple[list[T], list[T]]:
    ordered = sorted(set(candidates))
    calibration, _ = select_until_minimum(
        ordered,
        duration_for,
        calibration_seconds,
    )
    qualification, _ = select_until_minimum(
        ordered[len(calibration) :],
        duration_for,
        qualification_seconds,
    )
    return calibration, qualification


def select_disjoint_groups_if_available(
    candidates: Iterable[T],
    duration_for: Callable[[T], float],
    calibration_seconds: float,
    qualification_seconds: float,
) -> tuple[list[T], list[T]] | None:
    try:
        return select_disjoint_groups(
            candidates,
            duration_for,
            calibration_seconds,
            qualification_seconds,
        )
    except ValueError:
        return None


def select_disjoint_groups_by_key(
    candidates: Iterable[T],
    duration_for: Callable[[T], float],
    key_for: Callable[[T], str],
    calibration_seconds: float,
    qualification_seconds: float,
) -> tuple[list[T], list[T]]:
    calibration, qualification = select_disjoint_group_partitions_by_key(
        candidates,
        duration_for,
        key_for,
        (calibration_seconds, qualification_seconds),
    )
    return calibration, qualification


def select_disjoint_group_partitions_by_key(
    candidates: Iterable[T],
    duration_for: Callable[[T], float],
    key_for: Callable[[T], str],
    minimum_seconds: tuple[float, ...],
) -> tuple[list[T], ...]:
    if not minimum_seconds or any(minimum <= 0 for minimum in minimum_seconds):
        raise ValueError("group partition minimum durations must be positive")
    groups: dict[str, list[T]] = {}
    for candidate in sorted(set(candidates)):
        groups.setdefault(key_for(candidate), []).append(candidate)
    ordered_groups = [groups[key] for key in sorted(groups)]
    partitions: list[list[T]] = []
    next_group = 0
    for minimum in minimum_seconds:
        selected: list[T] = []
        total = 0.0
        while next_group < len(ordered_groups) and total < minimum:
            group = ordered_groups[next_group]
            selected.extend(group)
            total += sum(duration_for(candidate) for candidate in group)
            next_group += 1
        if total < minimum:
            raise ValueError(
                f"source cannot satisfy grouped minimum duration of {minimum} seconds"
            )
        partitions.append(selected)
    return tuple(partitions)


def select_groups_until_minimum_by_key(
    candidates: Iterable[T],
    duration_for: Callable[[T], float],
    key_for: Callable[[T], str],
    minimum_seconds: float,
) -> list[T]:
    groups: dict[str, list[T]] = {}
    for candidate in sorted(set(candidates)):
        groups.setdefault(key_for(candidate), []).append(candidate)
    selected: list[T] = []
    total = 0.0
    for key in sorted(groups):
        group = groups[key]
        selected.extend(group)
        total += sum(duration_for(item) for item in group)
        if total >= minimum_seconds:
            return selected
    raise ValueError(
        f"source cannot satisfy grouped minimum duration of {minimum_seconds} seconds"
    )


def select_only_keys(
    candidates: Iterable[T],
    key_for: Callable[[T], str],
    selected_keys: Iterable[str],
) -> list[T]:
    requested = set(selected_keys)
    if not requested:
        raise ValueError("at least one selection key is required")
    ordered = sorted(set(candidates))
    available = {key_for(candidate) for candidate in ordered}
    missing = requested - available
    if missing:
        raise ValueError(f"selection keys are unavailable: {sorted(missing)}")
    return [candidate for candidate in ordered if key_for(candidate) in requested]


def _digest(path: Path, algorithm: str) -> str:
    digest = hashlib.new(algorithm)
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _unique_lfs_wav_records(entries: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    seen_digests: set[str] = set()
    for entry in sorted(entries, key=lambda item: str(item.get("path", ""))):
        path = entry.get("path")
        lfs = entry.get("lfs")
        if (
            entry.get("type") != "file"
            or not isinstance(path, str)
            or not path.lower().endswith(".wav")
            or not isinstance(lfs, dict)
        ):
            continue
        digest = lfs.get("oid")
        size = lfs.get("size")
        if (
            not isinstance(digest, str)
            or len(digest) != 64
            or any(character not in "0123456789abcdef" for character in digest)
            or not isinstance(size, int)
            or size <= 0
            or digest in seen_digests
        ):
            continue
        seen_digests.add(digest)
        records.append({"path": path, "sha256": digest, "size": size})
    return records


def _download(url: str, destination: Path, algorithm: str, expected: str) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        if _digest(destination, algorithm) == expected:
            return
        destination.unlink()
    subprocess.run(
        [
            "curl",
            "-L",
            "--fail",
            "--silent",
            "--show-error",
            "--retry",
            "3",
            "--output",
            str(destination),
            url,
        ],
        check=True,
    )
    actual = _digest(destination, algorithm)
    if actual != expected:
        raise ValueError(
            f"checksum mismatch for {destination.name}: expected {expected}, received {actual}"
        )


def _duration(path: Path) -> float:
    ffprobe = shutil.which("ffprobe")
    if ffprobe is None:
        raise ValueError("ffprobe is required for router fixture preparation")
    completed = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
            str(path),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return float(completed.stdout.strip())


def _concatenate(inputs: list[Path], output: Path) -> None:
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise ValueError("ffmpeg is required for router fixture preparation")
    output.parent.mkdir(parents=True, exist_ok=True)
    list_path = output.with_suffix(".txt")
    list_path.write_text(
        "".join(f"file '{path.resolve()}'\n" for path in inputs),
        encoding="utf-8",
    )
    expected_duration = sum(_duration(path) for path in inputs)
    subprocess.run(
        [
            ffmpeg,
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-f",
            "concat",
            "-safe",
            "0",
            "-i",
            str(list_path),
            "-af",
            "aresample=16000,asetpts=N/SR/TB",
            "-ar",
            "16000",
            "-ac",
            "1",
            "-c:a",
            "flac",
            "-y",
            str(output),
        ],
        check=True,
    )
    actual_duration = _duration(output)
    tolerance = max(0.25, len(inputs) / 1_000)
    if abs(actual_duration - expected_duration) > tolerance:
        raise ValueError(
            f"concatenated duration mismatch for {output.name}: "
            f"expected {expected_duration}, received {actual_duration}"
        )


def _concatenate_decoded(
    inputs: list[Path],
    output: Path,
    trim_edge_silence: bool = False,
    source_channel: int | None = None,
) -> None:
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise ValueError("ffmpeg is required for decoded router fixture concatenation")
    output.parent.mkdir(parents=True, exist_ok=True)
    expected_duration = sum(_duration(path) for path in inputs)
    encoder = subprocess.Popen(
        [
            ffmpeg,
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-f",
            "f32le",
            "-ar",
            "16000",
            "-ac",
            "1",
            "-i",
            "pipe:0",
            "-c:a",
            "flac",
            "-y",
            str(output),
        ],
        stdin=subprocess.PIPE,
    )
    if encoder.stdin is None:
        encoder.terminate()
        raise ValueError("could not open FFmpeg encoder input")
    try:
        for path in inputs:
            if source_channel is not None and source_channel < 0:
                raise ValueError("decoded source channel must not be negative")
            filter_parts: list[str] = []
            if source_channel is not None:
                filter_parts.append(f"pan=mono|c0=c{source_channel}")
            if trim_edge_silence:
                filter_parts.extend([
                    "silenceremove=start_periods=1:start_threshold=-50dB",
                    "areverse",
                    "silenceremove=start_periods=1:start_threshold=-50dB",
                    "areverse",
                ])
            filters = ["-af", ",".join(filter_parts)] if filter_parts else []
            subprocess.run(
                [
                    ffmpeg,
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-nostdin",
                    "-i",
                    str(path),
                    *filters,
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
                check=True,
                stdout=encoder.stdin,
            )
        encoder.stdin.close()
        return_code = encoder.wait()
        if return_code != 0:
            raise subprocess.CalledProcessError(return_code, encoder.args)
    except BaseException:
        if not encoder.stdin.closed:
            encoder.stdin.close()
        encoder.terminate()
        encoder.wait()
        raise
    actual_duration = _duration(output)
    tolerance = max(0.25, len(inputs) / 1_000)
    if trim_edge_silence:
        if actual_duration <= 0 or actual_duration > expected_duration + tolerance:
            raise ValueError(
                f"trimmed concatenation duration mismatch for {output.name}: "
                f"source {expected_duration}, received {actual_duration}"
            )
    elif abs(actual_duration - expected_duration) > tolerance:
        raise ValueError(
            f"decoded concatenation duration mismatch for {output.name}: "
            f"expected {expected_duration}, received {actual_duration}"
        )


def _prepare_librispeech(source: dict[str, Any], output: Path) -> dict[str, Any]:
    archive = output / "downloads" / "librispeech-dev-clean.tar.gz"
    _download(source["url"], archive, "md5", source["md5"])
    extracted = output / "raw" / "librispeech"
    durations: dict[Path, float] = {}
    candidates: list[Path] = []
    with tarfile.open(archive, mode="r:gz") as bundle:
        members = sorted(
            (
                member
                for member in bundle.getmembers()
                if member.isfile()
                and member.name.startswith("LibriSpeech/dev-clean/")
                and member.name.endswith(".flac")
            ),
            key=lambda member: member.name,
        )
        for member in members:
            destination = extracted / Path(member.name).name
            if not destination.exists():
                destination.parent.mkdir(parents=True, exist_ok=True)
                payload = bundle.extractfile(member)
                if payload is None:
                    raise ValueError(f"could not extract {member.name}")
                with destination.open("wb") as target:
                    shutil.copyfileobj(payload, target)
            duration = _duration(destination)
            candidates.append(destination)
            durations[destination] = duration
    calibration, retired_v6, retired_v7, qualification = (
        select_disjoint_group_partitions_by_key(
            candidates,
            durations.__getitem__,
            key_for=lambda path: path.name.split("-", maxsplit=1)[0],
            minimum_seconds=(
                float(source["calibration_seconds"]),
                float(source["retired_seconds"]),
                float(source["retired_v7_seconds"]),
                float(source["minimum_seconds"]),
            ),
        )
    )
    calibration_output = output / "calibration-dialogue.flac"
    retired_v6_output = output / "librispeech-retired-v6-dialogue.flac"
    retired_v7_output = output / "librispeech-retired-v7-dialogue.flac"
    qualification_output = output / "dialogue.flac"
    _concatenate(calibration, calibration_output)
    _concatenate(retired_v6, retired_v6_output)
    _concatenate(retired_v7, retired_v7_output)
    _concatenate(qualification, qualification_output)

    def selected_files(paths: list[Path]) -> list[dict[str, Any]]:
        return [
            {
                "path": path.name,
                "duration_seconds": durations[path],
                "sha256": _digest(path, "sha256"),
            }
            for path in paths
        ]

    return {
        "identifier": source["identifier"],
        "official_url": source["official_url"],
        "license": source["license"],
        "archive_url": source["url"],
        "archive_md5": source["md5"],
        "calibration_files": selected_files(calibration),
        "retired_v6_files": selected_files(retired_v6),
        "retired_v7_files": selected_files(retired_v7),
        "qualification_files": selected_files(qualification),
        "outputs": {
            "calibration": calibration_output,
            "retired_v6": retired_v6_output,
            "retired_v7": retired_v7_output,
            "qualification": qualification_output,
        },
    }


def _vocalset_files(source: dict[str, Any]) -> list[dict[str, Any]]:
    revision = source["mirror_revision"]
    records: list[dict[str, Any]] = []
    for singer in source["singers"]:
        quoted_path = urllib.parse.quote(f"VocalSet/FULL/{singer}", safe="/")
        api = (
            f"https://huggingface.co/api/datasets/{source['mirror_repository']}"
            f"/tree/{revision}/{quoted_path}?recursive=true&expand=false&limit=1000"
        )
        request = urllib.request.Request(api, headers={"User-Agent": "sts-live-model-lab/1"})
        with urllib.request.urlopen(request) as response:
            listing = json.load(response)
        for entry in listing:
            path = entry.get("path", "")
            lfs = entry.get("lfs")
            if (
                entry.get("type") == "file"
                and isinstance(lfs, dict)
                and "/excerpts/" in path
                and "/spoken/" not in path
                and path.endswith(".wav")
            ):
                records.append({
                    "path": path,
                    "sha256": lfs["oid"],
                    "size": lfs["size"],
                })
    return sorted(records, key=lambda record: record["path"])


def _prepare_vocalset(source: dict[str, Any], output: Path) -> dict[str, Any]:
    revision = source["mirror_revision"]
    raw = output / "raw" / "vocalset"
    durations: dict[str, float] = {}
    local_paths: dict[str, Path] = {}
    candidates: list[str] = []
    records = _vocalset_files(source)
    records_by_path = {record["path"]: record for record in records}
    for record in records:
        path = record["path"]
        destination = raw / Path(path).name
        quoted_path = urllib.parse.quote(path, safe="/")
        url = (
            f"https://huggingface.co/datasets/{source['mirror_repository']}"
            f"/resolve/{revision}/{quoted_path}?download=true"
        )
        _download(url, destination, "sha256", record["sha256"])
        duration = _duration(destination)
        candidates.append(path)
        durations[path] = duration
        local_paths[path] = destination
    calibration, qualification = select_disjoint_groups_by_key(
        candidates,
        durations.__getitem__,
        key_for=lambda path: Path(path).parts[2],
        calibration_seconds=float(source["calibration_seconds"]),
        qualification_seconds=float(source["minimum_seconds"]),
    )
    calibration_output = output / "calibration-singing.flac"
    qualification_output = output / "singing.flac"
    _concatenate([local_paths[path] for path in calibration], calibration_output)
    _concatenate([local_paths[path] for path in qualification], qualification_output)

    def selected_files(paths: list[str]) -> list[dict[str, Any]]:
        return [
            {
                **records_by_path[path],
                "duration_seconds": durations[path],
            }
            for path in paths
        ]

    return {
        "identifier": source["identifier"],
        "official_url": source["official_url"],
        "license": source["license"],
        "mirror_repository": source["mirror_repository"],
        "mirror_revision": revision,
        "calibration_files": selected_files(calibration),
        "qualification_files": selected_files(qualification),
        "outputs": {
            "calibration": calibration_output,
            "qualification": qualification_output,
        },
    }


def _prepare_mir1k(source: dict[str, Any], output: Path) -> dict[str, Any]:
    archive = output / "downloads" / source["filename"]
    _download(source["url"], archive, "md5", source["md5"])
    bsdtar = shutil.which("bsdtar")
    if bsdtar is None:
        raise ValueError("bsdtar is required for MIR-1K fixture preparation")
    extracted = output / "raw" / "mir1k"
    candidates = sorted(
        path
        for path in extracted.rglob("*.wav")
        if "Wavfile" in path.parts
    )
    if not candidates:
        extracted.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [bsdtar, "-xf", str(archive), "-C", str(extracted)],
            check=True,
        )
        candidates = sorted(
            path
            for path in extracted.rglob("*.wav")
            if "Wavfile" in path.parts
        )
    if not candidates:
        raise ValueError("MIR-1K archive does not contain Wavfile clips")
    durations = {path: _duration(path) for path in candidates}
    singer_for = lambda path: path.stem.split("_", maxsplit=1)[0]
    retired_v6, retired_v7 = select_disjoint_group_partitions_by_key(
        candidates,
        durations.__getitem__,
        key_for=singer_for,
        minimum_seconds=(
            float(source["design_selection_seconds"]),
            float(source["retired_v7_selection_seconds"]),
        ),
    )
    retired_v6_output = output / "mir1k-retired-v6-singing.flac"
    retired_v7_output = output / "mir1k-retired-v7-singing.flac"
    _concatenate_decoded(
        retired_v6,
        retired_v6_output,
        trim_edge_silence=True,
        source_channel=int(source["singing_channel"]),
    )
    _concatenate_decoded(
        retired_v7,
        retired_v7_output,
        trim_edge_silence=True,
        source_channel=int(source["singing_channel"]),
    )
    retired_v6_processed_seconds = _duration(retired_v6_output)
    retired_v7_processed_seconds = _duration(retired_v7_output)
    if retired_v6_processed_seconds < float(source["minimum_design_seconds"]):
        raise ValueError("MIR-1K retired v6 singing duration is below design minimum")
    if retired_v7_processed_seconds < float(source["minimum_retired_v7_seconds"]):
        raise ValueError("MIR-1K retired v7 singing duration is below design minimum")

    def selected_files(paths: list[Path]) -> list[dict[str, Any]]:
        return [
            {
                "path": str(path.relative_to(extracted)),
                "duration_seconds": durations[path],
                "sha256": _digest(path, "sha256"),
            }
            for path in paths
        ]

    return {
        "identifier": source["identifier"],
        "official_url": source["official_url"],
        "mirror_url": source["mirror_url"],
        "mirror_doi": source["mirror_doi"],
        "license": source["license"],
        "usage": source["usage"],
        "archive_url": source["url"],
        "archive_md5": source["md5"],
        "singing_channel": source["singing_channel"],
        "preprocessing": {
            "edge_silence_only": True,
            "internal_pauses_preserved": True,
            "threshold_db": -50,
        },
        "retired_v6_singers": sorted({singer_for(path) for path in retired_v6}),
        "retired_v7_singers": sorted({singer_for(path) for path in retired_v7}),
        "retired_v6_files": selected_files(retired_v6),
        "retired_v7_files": selected_files(retired_v7),
        "raw_retired_v6_seconds": sum(durations[path] for path in retired_v6),
        "raw_retired_v7_seconds": sum(durations[path] for path in retired_v7),
        "processed_retired_v6_seconds": retired_v6_processed_seconds,
        "processed_retired_v7_seconds": retired_v7_processed_seconds,
        "outputs": {
            "retired_v6": retired_v6_output,
            "retired_v7": retired_v7_output,
        },
    }


def _huggingface_tree(
    repository: str,
    revision: str,
    path: str,
) -> list[dict[str, Any]]:
    quoted_path = urllib.parse.quote(path, safe="/")
    url = (
        f"https://huggingface.co/api/datasets/{repository}/tree/"
        f"{revision}/{quoted_path}?limit=1000"
    )
    request = urllib.request.Request(url, headers={"User-Agent": "sts-live-model-lab/1"})
    with urllib.request.urlopen(request) as response:
        listing = json.load(response)
    if not isinstance(listing, list) or len(listing) >= 1_000:
        raise ValueError(f"incomplete Hugging Face tree listing for {path}")
    return listing


def _prepare_gtsinger(source: dict[str, Any], output: Path) -> dict[str, Any]:
    repository = source["repository"]
    revision = source["revision"]
    singer_root = f"{source['language']}/{source['singer']}"
    entries: list[dict[str, Any]] = []
    for technique in source["techniques"]:
        technique_root = f"{singer_root}/{technique}"
        songs = [
            entry["path"]
            for entry in _huggingface_tree(repository, revision, technique_root)
            if entry.get("type") == "directory"
        ]
        if not songs:
            raise ValueError(f"GTSinger technique has no songs: {technique}")
        for song in sorted(songs):
            group_root = f"{song}/{source['group']}"
            entries.extend(_huggingface_tree(repository, revision, group_root))
    records = _unique_lfs_wav_records(entries)
    if not records:
        raise ValueError("GTSinger selection contains no checksum-pinned WAV files")

    raw = output / "raw" / "gtsinger"
    selected_records: list[dict[str, Any]] = []
    selected_paths: list[Path] = []
    raw_seconds = 0.0

    def download(record: dict[str, Any]) -> tuple[dict[str, Any], Path]:
        destination = raw / record["path"]
        quoted_path = urllib.parse.quote(record["path"], safe="/")
        url = (
            f"https://huggingface.co/datasets/{repository}/resolve/"
            f"{revision}/{quoted_path}?download=true"
        )
        _download(url, destination, "sha256", record["sha256"])
        return record, destination

    selection_seconds = float(source["selection_seconds"])
    with ThreadPoolExecutor(max_workers=8) as executor:
        for start in range(0, len(records), 16):
            batch = records[start : start + 16]
            downloaded = list(executor.map(download, batch))
            for record, destination in downloaded:
                duration = _duration(destination)
                selected_records.append({**record, "duration_seconds": duration})
                selected_paths.append(destination)
                raw_seconds += duration
                if raw_seconds >= selection_seconds:
                    break
            if raw_seconds >= selection_seconds:
                break
    if raw_seconds < selection_seconds:
        raise ValueError("GTSinger source cannot satisfy the selected raw duration")

    singing_output = output / "gtsinger-singing.flac"
    _concatenate_decoded(selected_paths, singing_output, trim_edge_silence=True)
    processed_seconds = _duration(singing_output)
    if processed_seconds < float(source["minimum_seconds"]):
        raise ValueError("GTSinger processed singing duration is below minimum")
    return {
        "identifier": source["identifier"],
        "official_url": source["official_url"],
        "repository": repository,
        "revision": revision,
        "license": source["license"],
        "usage": source["usage"],
        "language": source["language"],
        "singer": source["singer"],
        "techniques": source["techniques"],
        "group": source["group"],
        "preprocessing": {
            "edge_silence_only": True,
            "internal_pauses_preserved": True,
            "threshold_db": -50,
        },
        "selected_files": selected_records,
        "raw_selected_seconds": raw_seconds,
        "processed_seconds": processed_seconds,
        "output": singing_output,
    }


def _prepare_ravdess(source: dict[str, Any], output: Path) -> dict[str, Any]:
    raw = output / "raw" / "ravdess"

    def prepare_channel(
        channel: dict[str, Any],
        expected_channel: str,
        output_name: str,
    ) -> tuple[dict[str, Any], Path, Path]:
        archive = output / "downloads" / channel["filename"]
        _download(channel["url"], archive, "md5", channel["md5"])
        extracted = raw / output_name
        durations: dict[Path, float] = {}
        candidates: list[Path] = []
        with zipfile.ZipFile(archive) as bundle:
            members = sorted(
                name
                for name in bundle.namelist()
                if not name.endswith("/") and name.lower().endswith(".wav")
            )
            for member in members:
                filename = Path(member).name
                parts = filename.removesuffix(".wav").split("-")
                if len(parts) != 7 or parts[0] != "03" or parts[1] != expected_channel:
                    raise ValueError(f"unexpected RAVDESS filename: {filename}")
                destination = extracted / filename
                if not destination.exists():
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.open(member) as payload, destination.open("wb") as target:
                        shutil.copyfileobj(payload, target)
                candidates.append(destination)
                durations[destination] = _duration(destination)
        key_for = lambda path: path.stem.split("-")[-1]
        design_actors = list(channel["design_actors"])
        qualification_actors = list(channel["qualification_actors"])
        if set(design_actors) & set(qualification_actors):
            raise ValueError(f"RAVDESS {output_name} actor sets overlap")
        design = select_only_keys(
            candidates,
            key_for=key_for,
            selected_keys=design_actors,
        )
        qualification = select_only_keys(
            candidates,
            key_for=key_for,
            selected_keys=qualification_actors,
        )
        raw_design_seconds = sum(durations[path] for path in design)
        raw_qualification_seconds = sum(durations[path] for path in qualification)
        design_output = output / f"ravdess-calibration-{output_name}.flac"
        qualification_output = output / f"ravdess-{output_name}.flac"
        _concatenate_decoded(design, design_output, trim_edge_silence=True)
        _concatenate_decoded(qualification, qualification_output, trim_edge_silence=True)
        design_seconds = _duration(design_output)
        qualification_seconds = _duration(qualification_output)
        if design_seconds < float(channel["minimum_design_seconds"]):
            raise ValueError(f"RAVDESS {output_name} design duration is below minimum")
        if qualification_seconds < float(channel["minimum_seconds"]):
            raise ValueError(f"RAVDESS {output_name} qualification duration is below minimum")

        def selected_files(paths: list[Path]) -> list[dict[str, Any]]:
            return [
                {
                    "path": path.name,
                    "actor": key_for(path),
                    "duration_seconds": durations[path],
                    "sha256": _digest(path, "sha256"),
                }
                for path in paths
            ]

        return ({
            "filename": channel["filename"],
            "url": channel["url"],
            "md5": channel["md5"],
            "minimum_design_seconds": channel["minimum_design_seconds"],
            "minimum_seconds": channel["minimum_seconds"],
            "design_actors": design_actors,
            "qualification_actors": qualification_actors,
            "preprocessing": {
                "edge_silence_only": True,
                "internal_pauses_preserved": True,
                "threshold_db": -50,
                "ffmpeg_filter": (
                    "silenceremove=start_periods=1:start_threshold=-50dB,"
                    "areverse,silenceremove=start_periods=1:"
                    "start_threshold=-50dB,areverse"
                ),
            },
            "raw_design_seconds": raw_design_seconds,
            "raw_qualification_seconds": raw_qualification_seconds,
            "processed_design_seconds": design_seconds,
            "processed_qualification_seconds": qualification_seconds,
            "design_files": selected_files(design),
            "qualification_files": selected_files(qualification),
        }, design_output, qualification_output)

    dialogue, design_dialogue_output, dialogue_output = prepare_channel(
        source["dialogue"],
        expected_channel="01",
        output_name="dialogue",
    )
    singing, design_singing_output, singing_output = prepare_channel(
        source["singing"],
        expected_channel="02",
        output_name="singing",
    )
    return {
        "identifier": source["identifier"],
        "official_url": source["official_url"],
        "version": source["version"],
        "license": source["license"],
        "usage": source["usage"],
        "dialogue": dialogue,
        "singing": singing,
        "outputs": {
            "design_dialogue": design_dialogue_output,
            "design_singing": design_singing_output,
            "dialogue": dialogue_output,
            "singing": singing_output,
        },
    }


def prepare_router_fixtures(fixtures_path: Path, output: Path) -> int:
    fixtures_path = fixtures_path.resolve()
    repository = fixtures_path.parents[2]
    manifest = json.loads(fixtures_path.read_text(encoding="utf-8"))
    qualification = manifest.get("router_qualification")
    if not isinstance(qualification, dict) or qualification.get("schema_version") != 1:
        raise ValueError("fixture manifest does not define router qualification sources")
    sources = qualification.get("sources")
    if not isinstance(sources, dict):
        raise ValueError("router qualification sources are invalid")

    output = output.resolve()
    dialogue = _prepare_librispeech(sources["dialogue"], output)
    singing = _prepare_vocalset(sources["singing"], output)
    qualification_source = _prepare_ravdess(sources["qualification"], output)
    mir1k = _prepare_mir1k(sources["qualification_singing"], output)
    gtsinger = _prepare_gtsinger(sources["qualification_singing_v8"], output)
    dialogue_outputs = dialogue.pop("outputs")
    singing_outputs = singing.pop("outputs")
    qualification_outputs = qualification_source.pop("outputs")
    mir1k_outputs = mir1k.pop("outputs")
    gtsinger_output = gtsinger.pop("output")
    ravdess_design_dialogue_output = qualification_outputs["design_dialogue"]
    ravdess_design_singing_output = qualification_outputs["design_singing"]
    ravdess_retired_dialogue_output = qualification_outputs["dialogue"]
    ravdess_retired_singing_output = qualification_outputs["singing"]
    retired_singing_output = singing_outputs["qualification"]
    calibration_dialogue_output = dialogue_outputs["calibration"]
    retired_v6_dialogue_output = dialogue_outputs["retired_v6"]
    retired_v7_dialogue_output = dialogue_outputs["retired_v7"]
    calibration_singing_output = singing_outputs["calibration"]
    dialogue_output = dialogue_outputs["qualification"]
    retired_v6_singing_output = mir1k_outputs["retired_v6"]
    retired_v7_singing_output = mir1k_outputs["retired_v7"]
    singing_output = gtsinger_output
    dialogue_seconds = _duration(dialogue_output)
    singing_seconds = _duration(singing_output)
    retired_v6_dialogue_seconds = _duration(retired_v6_dialogue_output)
    retired_v7_dialogue_seconds = _duration(retired_v7_dialogue_output)
    retired_v6_singing_seconds = _duration(retired_v6_singing_output)
    retired_v7_singing_seconds = _duration(retired_v7_singing_output)
    retired_singing_seconds = _duration(retired_singing_output)
    ravdess_design_dialogue_seconds = _duration(ravdess_design_dialogue_output)
    ravdess_design_singing_seconds = _duration(ravdess_design_singing_output)
    ravdess_retired_dialogue_seconds = _duration(ravdess_retired_dialogue_output)
    ravdess_retired_singing_seconds = _duration(ravdess_retired_singing_output)
    calibration_dialogue_seconds = _duration(calibration_dialogue_output)
    calibration_singing_seconds = _duration(calibration_singing_output)

    calibration_cases: list[dict[str, Any]] = []
    for fixture in manifest["cases"]:
        calibration_cases.append({
            "id": fixture["id"],
            "route_kind": fixture["route_kind"],
            "duration_seconds": fixture["duration_seconds"],
            "vocal_candidate": fixture["dialogue_reference"],
            "sha256": _digest(repository / fixture["dialogue_reference"], "sha256"),
            "source": "sts-live-separator-fixture",
        })
    calibration_cases.extend([
        {
            "id": "librispeech-calibration-dialogue",
            "route_kind": "dialogue",
            "duration_seconds": calibration_dialogue_seconds,
            "vocal_candidate": str(calibration_dialogue_output.relative_to(repository)),
            "sha256": _digest(calibration_dialogue_output, "sha256"),
            "source": dialogue["identifier"],
        },
        {
            "id": "librispeech-retired-v6-dialogue",
            "route_kind": "dialogue",
            "duration_seconds": retired_v6_dialogue_seconds,
            "vocal_candidate": str(retired_v6_dialogue_output.relative_to(repository)),
            "sha256": _digest(retired_v6_dialogue_output, "sha256"),
            "source": dialogue["identifier"],
        },
        {
            "id": "librispeech-retired-v7-dialogue",
            "route_kind": "dialogue",
            "duration_seconds": retired_v7_dialogue_seconds,
            "vocal_candidate": str(retired_v7_dialogue_output.relative_to(repository)),
            "sha256": _digest(retired_v7_dialogue_output, "sha256"),
            "source": dialogue["identifier"],
        },
        {
            "id": "vocalset-calibration-singing",
            "route_kind": "singing",
            "duration_seconds": calibration_singing_seconds,
            "vocal_candidate": str(calibration_singing_output.relative_to(repository)),
            "sha256": _digest(calibration_singing_output, "sha256"),
            "source": singing["identifier"],
        },
        {
            "id": "vocalset-retired-v2-singing",
            "route_kind": "singing",
            "duration_seconds": retired_singing_seconds,
            "vocal_candidate": str(retired_singing_output.relative_to(repository)),
            "sha256": _digest(retired_singing_output, "sha256"),
            "source": singing["identifier"],
        },
        {
            "id": "ravdess-retired-v3-dialogue",
            "route_kind": "dialogue",
            "duration_seconds": ravdess_design_dialogue_seconds,
            "vocal_candidate": str(ravdess_design_dialogue_output.relative_to(repository)),
            "sha256": _digest(ravdess_design_dialogue_output, "sha256"),
            "source": qualification_source["identifier"],
        },
        {
            "id": "ravdess-retired-v3-singing",
            "route_kind": "singing",
            "duration_seconds": ravdess_design_singing_seconds,
            "vocal_candidate": str(ravdess_design_singing_output.relative_to(repository)),
            "sha256": _digest(ravdess_design_singing_output, "sha256"),
            "source": qualification_source["identifier"],
        },
        {
            "id": "ravdess-retired-v4-dialogue",
            "route_kind": "dialogue",
            "duration_seconds": ravdess_retired_dialogue_seconds,
            "vocal_candidate": str(ravdess_retired_dialogue_output.relative_to(repository)),
            "sha256": _digest(ravdess_retired_dialogue_output, "sha256"),
            "source": qualification_source["identifier"],
        },
        {
            "id": "ravdess-retired-v5-singing",
            "route_kind": "singing",
            "duration_seconds": ravdess_retired_singing_seconds,
            "vocal_candidate": str(ravdess_retired_singing_output.relative_to(repository)),
            "sha256": _digest(ravdess_retired_singing_output, "sha256"),
            "source": qualification_source["identifier"],
        },
        {
            "id": "mir1k-retired-v6-singing",
            "route_kind": "singing",
            "duration_seconds": retired_v6_singing_seconds,
            "vocal_candidate": str(retired_v6_singing_output.relative_to(repository)),
            "sha256": _digest(retired_v6_singing_output, "sha256"),
            "source": mir1k["identifier"],
        },
        {
            "id": "mir1k-retired-v7-singing",
            "route_kind": "singing",
            "duration_seconds": retired_v7_singing_seconds,
            "vocal_candidate": str(retired_v7_singing_output.relative_to(repository)),
            "sha256": _digest(retired_v7_singing_output, "sha256"),
            "source": mir1k["identifier"],
        },
    ])
    cases = [
        {
            "id": "librispeech-unseen-v8-dialogue",
            "route_kind": "dialogue",
            "duration_seconds": dialogue_seconds,
            "vocal_candidate": str(dialogue_output.relative_to(repository)),
            "sha256": _digest(dialogue_output, "sha256"),
            "source": dialogue["identifier"],
        },
        {
            "id": "gtsinger-unseen-v8-singing",
            "route_kind": "singing",
            "duration_seconds": singing_seconds,
            "vocal_candidate": str(singing_output.relative_to(repository)),
            "sha256": _digest(singing_output, "sha256"),
            "source": gtsinger["identifier"],
        },
    ]
    payload = {
        "schema_version": 1,
        "annotation_version": qualification["annotation_version"],
        "cases": cases,
        "calibration_cases": calibration_cases,
        "sources": [dialogue, singing, qualification_source, mir1k, gtsinger],
    }
    index = output / "index.json"
    index.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps({
        "output": str(index),
        "cases": len(cases),
        "total_seconds": sum(case["duration_seconds"] for case in cases),
        "dialogue_seconds": sum(
            case["duration_seconds"] for case in cases if case["route_kind"] == "dialogue"
        ),
        "singing_seconds": singing_seconds,
        "calibration_seconds": sum(case["duration_seconds"] for case in calibration_cases),
    }, indent=2, sort_keys=True))
    return 0
