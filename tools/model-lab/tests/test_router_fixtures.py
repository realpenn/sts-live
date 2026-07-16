import unittest
import shutil
import tempfile
import wave
import math
from pathlib import Path

import numpy as np

from model_lab.router_fixtures import (
    _unique_lfs_wav_records,
    select_disjoint_groups,
    select_disjoint_group_partitions_by_key,
    select_disjoint_groups_by_key,
    select_disjoint_groups_if_available,
    select_groups_until_minimum_by_key,
    select_only_keys,
    select_until_minimum,
    _concatenate_decoded,
    _duration,
)


class RouterFixtureSelectionTests(unittest.TestCase):
    def test_selects_only_unique_checksum_pinned_huggingface_wavs(self) -> None:
        entries = [
            {"type": "file", "path": "b.wav", "lfs": {"oid": "b" * 64, "size": 2}},
            {"type": "file", "path": "a.wav", "lfs": {"oid": "a" * 64, "size": 1}},
            {"type": "file", "path": "copy.wav", "lfs": {"oid": "a" * 64, "size": 1}},
            {"type": "file", "path": "notes.json", "lfs": {"oid": "c" * 64, "size": 3}},
            {"type": "file", "path": "pointer.wav"},
            {"type": "directory", "path": "folder.wav", "lfs": {"oid": "d" * 64, "size": 4}},
        ]

        self.assertEqual(
            _unique_lfs_wav_records(entries),
            [
                {"path": "a.wav", "sha256": "a" * 64, "size": 1},
                {"path": "b.wav", "sha256": "b" * 64, "size": 2},
            ],
        )

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg required")
    def test_decoded_concatenation_has_no_per_file_timestamp_gaps(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            first = root / "first.wav"
            second = root / "second.wav"
            output = root / "combined.flac"
            for path, frame_count in ((first, 48_000), (second, 24_000)):
                with wave.open(str(path), "wb") as target:
                    target.setnchannels(1)
                    target.setsampwidth(2)
                    target.setframerate(48_000)
                    target.writeframes(b"\0\0" * frame_count)

            _concatenate_decoded([first, second], output)

            self.assertAlmostEqual(_duration(output), 1.5, delta=0.01)

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg required")
    def test_decoded_concatenation_trims_only_edge_silence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.wav"
            output = root / "trimmed.flac"
            sample_rate = 48_000
            silence = [0] * (sample_rate // 2)
            tone = [
                int(12_000 * math.sin(2 * math.pi * 220 * index / sample_rate))
                for index in range(sample_rate)
            ]
            samples = np.asarray(silence + tone + silence, dtype="<i2")
            with wave.open(str(source), "wb") as target:
                target.setnchannels(1)
                target.setsampwidth(2)
                target.setframerate(sample_rate)
                target.writeframes(samples.tobytes())

            _concatenate_decoded([source], output, trim_edge_silence=True)

            self.assertAlmostEqual(_duration(output), 1.0, delta=0.05)

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg required")
    def test_decoded_concatenation_selects_stereo_source_channel(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "stereo.wav"
            output = root / "right-channel.flac"
            sample_rate = 48_000
            silence = np.zeros(sample_rate // 2, dtype=np.int16)
            tone = np.asarray([
                int(12_000 * math.sin(2 * math.pi * 220 * index / sample_rate))
                for index in range(sample_rate)
            ], dtype=np.int16)
            right = np.concatenate((silence, tone, silence))
            left = np.zeros(right.size, dtype=np.int16)
            stereo = np.column_stack((left, right)).astype("<i2")
            with wave.open(str(source), "wb") as target:
                target.setnchannels(2)
                target.setsampwidth(2)
                target.setframerate(sample_rate)
                target.writeframes(stereo.tobytes())

            _concatenate_decoded(
                [source],
                output,
                trim_edge_silence=True,
                source_channel=1,
            )

            self.assertAlmostEqual(_duration(output), 1.0, delta=0.05)

    def test_selects_sorted_unique_files_until_minimum_duration(self) -> None:
        durations = {"b.wav": 4.0, "a.wav": 3.0, "c.wav": 5.0}

        selected, total = select_until_minimum(
            ["c.wav", "b.wav", "a.wav", "b.wav"],
            durations.__getitem__,
            minimum_seconds=7.0,
        )

        self.assertEqual(selected, ["a.wav", "b.wav"])
        self.assertEqual(total, 7.0)

    def test_rejects_a_source_that_cannot_meet_the_minimum(self) -> None:
        with self.assertRaisesRegex(ValueError, "minimum duration"):
            select_until_minimum(
                ["a.wav"],
                lambda _: 2.0,
                minimum_seconds=3.0,
            )

    def test_selects_disjoint_calibration_and_qualification_groups(self) -> None:
        durations = {"d": 4.0, "a": 3.0, "c": 2.0, "b": 4.0}

        calibration, qualification = select_disjoint_groups(
            ["d", "a", "c", "b"],
            durations.__getitem__,
            calibration_seconds=7.0,
            qualification_seconds=6.0,
        )

        self.assertEqual(calibration, ["a", "b"])
        self.assertEqual(qualification, ["c", "d"])
        self.assertTrue(set(calibration).isdisjoint(qualification))

    def test_waits_for_an_extra_candidate_when_first_group_overshoots(self) -> None:
        durations = {"a": 4.0, "b": 3.0, "c": 4.0, "d": 2.0}

        self.assertIsNone(select_disjoint_groups_if_available(
            ["a", "b", "c"],
            durations.__getitem__,
            calibration_seconds=5.0,
            qualification_seconds=6.0,
        ))
        self.assertEqual(
            select_disjoint_groups_if_available(
                ["a", "b", "c", "d"],
                durations.__getitem__,
                calibration_seconds=5.0,
                qualification_seconds=6.0,
            ),
            (["a", "b"], ["c", "d"]),
        )

    def test_keeps_complete_speakers_on_one_side_of_the_split(self) -> None:
        durations = {
            "a-1": 3.0,
            "a-2": 3.0,
            "b-1": 4.0,
            "c-1": 2.0,
            "c-2": 2.0,
        }

        calibration, qualification = select_disjoint_groups_by_key(
            durations,
            durations.__getitem__,
            key_for=lambda candidate: candidate.split("-")[0],
            calibration_seconds=5.0,
            qualification_seconds=6.0,
        )

        self.assertEqual(calibration, ["a-1", "a-2"])
        self.assertEqual(qualification, ["b-1", "c-1", "c-2"])
        self.assertTrue(
            {candidate.split("-")[0] for candidate in calibration}.isdisjoint(
                candidate.split("-")[0] for candidate in qualification
            )
        )

    def test_partitions_complete_speakers_across_retired_and_new_final_sets(self) -> None:
        durations = {
            "a-1": 3.0,
            "a-2": 3.0,
            "b-1": 4.0,
            "c-1": 2.0,
            "c-2": 2.0,
            "d-1": 5.0,
        }

        design, retired, qualification = select_disjoint_group_partitions_by_key(
            durations,
            durations.__getitem__,
            key_for=lambda candidate: candidate.split("-")[0],
            minimum_seconds=(5.0, 4.0, 5.0),
        )

        self.assertEqual(design, ["a-1", "a-2"])
        self.assertEqual(retired, ["b-1"])
        self.assertEqual(qualification, ["c-1", "c-2", "d-1"])
        subject_sets = [
            {candidate.split("-")[0] for candidate in partition}
            for partition in (design, retired, qualification)
        ]
        self.assertTrue(subject_sets[0].isdisjoint(subject_sets[1]))
        self.assertTrue(subject_sets[0].isdisjoint(subject_sets[2]))
        self.assertTrue(subject_sets[1].isdisjoint(subject_sets[2]))

    def test_selects_complete_actor_groups_for_external_qualification(self) -> None:
        durations = {
            "01-take-a": 2.0,
            "01-take-b": 3.0,
            "02-take-a": 2.0,
            "02-take-b": 3.0,
            "03-take-c": 4.0,
        }

        selected = select_groups_until_minimum_by_key(
            durations,
            durations.__getitem__,
            key_for=lambda candidate: candidate.split("-")[-1],
            minimum_seconds=7.0,
        )

        self.assertEqual(selected, ["01-take-a", "02-take-a", "01-take-b", "02-take-b"])

    def test_selects_explicit_disjoint_actor_sets(self) -> None:
        candidates = ["take-a-01", "take-b-01", "take-a-02", "take-a-03"]

        design = select_only_keys(
            candidates,
            key_for=lambda candidate: candidate.split("-")[-1],
            selected_keys=["01", "02"],
        )
        qualification = select_only_keys(
            candidates,
            key_for=lambda candidate: candidate.split("-")[-1],
            selected_keys=["03"],
        )

        self.assertEqual(design, ["take-a-01", "take-a-02", "take-b-01"])
        self.assertEqual(qualification, ["take-a-03"])
        self.assertTrue(set(design).isdisjoint(qualification))


if __name__ == "__main__":
    unittest.main()
