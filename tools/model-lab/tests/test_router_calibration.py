import unittest

from model_lab.router_calibration import evaluate_scale, fit_scale


def fixture(kind: str, vocal: float, speech: float, count: int = 100) -> dict:
    return {
        "route_kind": kind,
        "duration_seconds": count * 0.48,
        "windows": [
            {
                "sample_offset": index * 7680,
                "singing": vocal,
                "humming": 0.0,
                "speech": speech,
            }
            for index in range(count)
        ],
    }


class RouterCalibrationTests(unittest.TestCase):
    def test_evaluates_written_router_boundaries_after_scaling(self) -> None:
        metrics = evaluate_scale(
            [
                fixture("dialogue", vocal=0.0001, speech=0.9),
                fixture("singing", vocal=0.001, speech=0.1),
            ],
            scale=0.001,
        )

        self.assertEqual(metrics["singing_recall"], 1.0)
        self.assertEqual(metrics["singing_sent_as_dialogue_ratio"], 0.0)
        self.assertEqual(metrics["dialogue_recall"], 1.0)

    def test_fits_midpoint_of_acceptable_scale_interval(self) -> None:
        result = fit_scale([
            fixture("dialogue", vocal=0.0001, speech=0.9),
            fixture("singing", vocal=0.001, speech=0.1),
        ])

        self.assertGreater(result["scale"], result["acceptable_scale_minimum"])
        self.assertLess(result["scale"], result["acceptable_scale_maximum"])
        self.assertTrue(result["metrics"]["accepted"])
        self.assertEqual(result["singing_hangover_windows"], 0)

    def test_hangover_bridges_a_short_singing_evidence_drop(self) -> None:
        singing = {
            "route_kind": "singing",
            "duration_seconds": 0.96,
            "windows": [
                {"sample_offset": 0, "singing": 0.6, "humming": 0.0, "speech": 0.1},
                {"sample_offset": 7680, "singing": 0.0, "humming": 0.0, "speech": 0.8},
            ],
        }

        without_hangover = evaluate_scale([singing], scale=1.0)
        with_hangover = evaluate_scale(
            [singing],
            scale=1.0,
            singing_hangover_windows=1,
        )

        self.assertEqual(without_hangover["singing_recall"], 0.5)
        self.assertEqual(with_hangover["singing_recall"], 1.0)
        self.assertEqual(with_hangover["singing_sent_as_dialogue_ratio"], 0.0)

    def test_fits_probability_projection_near_identity_scale(self) -> None:
        result = fit_scale([
            fixture("dialogue", vocal=0.1, speech=0.9),
            fixture("singing", vocal=0.9, speech=0.1),
        ])

        self.assertGreater(result["scale"], 0.5)
        self.assertLess(result["scale"], 2.0)
        self.assertTrue(result["metrics"]["accepted"])


if __name__ == "__main__":
    unittest.main()
