import math
import tempfile
import unittest
from pathlib import Path

import numpy as np

from model_lab.router_projection import (
    balanced_sample_weights,
    apply_mlp_projection,
    apply_projection,
    fit_linear_head,
    fit_mlp_head,
    export_projection_resource,
    load_projection_resource,
    project_route_score,
)


class RouterProjectionTests(unittest.TestCase):
    def test_round_trips_projection_through_float32_resource(self) -> None:
        projection = {
            "schema_version": 1,
            "kind": "yamnet_embedding_mlp_head",
            "feature_transform": "identity",
            "feature_indices": [0, 1],
            "feature_means": [0.25, -0.5],
            "feature_standard_deviations": [2.0, 0.5],
            "hidden_units": 1,
            "hidden_weights": [1.0, -2.0],
            "hidden_biases": [0.125],
            "output_weights": [1.5],
            "output_bias": -0.25,
            "training": {"balanced_accuracy": 1.0},
            "calibration": {"metrics": {"accepted": True}},
        }
        features = np.asarray([1.0, -0.25], dtype=np.float32)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            metadata = root / "head.json"
            weights = root / "head.bin"

            export_projection_resource(projection, weights, metadata)
            restored = load_projection_resource(metadata)

        self.assertAlmostEqual(
            apply_projection(features, restored),
            apply_projection(features, projection),
            places=6,
        )
        self.assertEqual(restored["training"], projection["training"])
        self.assertEqual(restored["calibration"], projection["calibration"])

    def test_balances_each_class_and_source_group(self) -> None:
        labels = np.asarray([0, 0, 0, 0, 1, 1, 1], dtype=np.float32)
        groups = np.asarray(["a", "a", "a", "b", "c", "c", "d"])

        weights = balanced_sample_weights(labels, groups)

        self.assertAlmostEqual(float(weights[labels == 0].sum()), 3.5)
        self.assertAlmostEqual(float(weights[labels == 1].sum()), 3.5)
        self.assertAlmostEqual(float(weights[groups == "a"].sum()), 1.75)
        self.assertAlmostEqual(float(weights[groups == "b"].sum()), 1.75)
        self.assertAlmostEqual(float(weights[groups == "c"].sum()), 1.75)
        self.assertAlmostEqual(float(weights[groups == "d"].sum()), 1.75)

    def test_applies_group_multipliers_without_unbalancing_classes(self) -> None:
        labels = np.asarray([0, 0, 0, 0, 1, 1, 1], dtype=np.float32)
        groups = np.asarray(["a", "a", "a", "b", "c", "c", "d"])

        weights = balanced_sample_weights(
            labels,
            groups,
            group_multipliers={"b": 3.0, "d": 3.0},
        )

        self.assertAlmostEqual(float(weights[labels == 0].sum()), 3.5)
        self.assertAlmostEqual(float(weights[labels == 1].sum()), 3.5)
        self.assertAlmostEqual(float(weights[groups == "b"][0] / weights[groups == "a"][0]), 3.0)
        self.assertAlmostEqual(float(weights[groups == "d"][0] / weights[groups == "c"][0]), 3.0)

    def test_applies_versioned_log_score_linear_projection(self) -> None:
        scores = np.ones(521, dtype=np.float32)
        scores[2] = math.exp(-1)
        scores[132] = 0.4
        projection = {
            "feature_transform": "natural_log_clamp_1e-7",
            "feature_indices": [0, 2],
            "feature_means": [0.0, 0.0],
            "feature_standard_deviations": [1.0, 1.0],
            "weights": [2.0, -1.0],
            "bias": 0.0,
        }

        probability = apply_projection(scores, projection)
        route_score = project_route_score(scores, projection)

        self.assertAlmostEqual(probability, 1 / (1 + math.exp(-1)), places=6)
        self.assertAlmostEqual(route_score["speech"], 1 - probability, places=7)
        self.assertAlmostEqual(route_score["singing"], probability, places=7)
        self.assertEqual(route_score["humming"], 0.0)
        self.assertEqual(route_score["music"], float(scores[132]))

    def test_fits_sparse_head_that_separates_synthetic_classes(self) -> None:
        features = np.asarray([
            [0.01, 0.4, 0.2],
            [0.02, 0.5, 0.1],
            [0.03, 0.3, 0.2],
            [0.04, 0.6, 0.1],
            [0.70, 0.4, 0.2],
            [0.80, 0.5, 0.1],
            [0.90, 0.3, 0.2],
            [0.95, 0.6, 0.1],
        ], dtype=np.float32)
        labels = np.asarray([0, 0, 0, 0, 1, 1, 1, 1], dtype=np.float32)

        projection = fit_linear_head(
            features,
            labels,
            maximum_features=2,
            epochs=120,
        )
        predictions = np.asarray([
            apply_projection(row, projection) >= 0.5
            for row in features
        ])

        self.assertIn(0, projection["feature_indices"])
        self.assertGreaterEqual(np.mean(predictions == labels), 0.95)

    def test_applies_versioned_single_hidden_layer_projection(self) -> None:
        scores = np.ones(521, dtype=np.float32)
        scores[2] = math.exp(-1)
        projection = {
            "feature_transform": "natural_log_clamp_1e-7",
            "feature_indices": [0, 2],
            "feature_means": [0.0, 0.0],
            "feature_standard_deviations": [1.0, 1.0],
            "hidden_units": 2,
            "hidden_weights": [0.0, 0.0, -1.0, 1.0],
            "hidden_biases": [0.0, 0.0],
            "output_weights": [2.0, 0.0],
            "output_bias": 0.0,
        }

        probability = apply_mlp_projection(scores, projection)

        self.assertAlmostEqual(probability, 1 / (1 + math.exp(-2)), places=6)

    def test_projects_route_from_identity_transformed_embedding(self) -> None:
        scores = np.zeros(521, dtype=np.float32)
        scores[132] = 0.4
        embedding = np.asarray([2.0, -1.0], dtype=np.float32)
        projection = {
            "kind": "yamnet_embedding_mlp_head",
            "feature_transform": "identity",
            "feature_indices": [0, 1],
            "feature_means": [0.0, 0.0],
            "feature_standard_deviations": [1.0, 1.0],
            "hidden_units": 1,
            "hidden_weights": [1.0, 0.0],
            "hidden_biases": [0.0],
            "output_weights": [1.0],
            "output_bias": 0.0,
        }

        route_score = project_route_score(scores, projection, embedding)

        self.assertAlmostEqual(route_score["singing"], 1 / (1 + math.exp(-2)), places=6)
        self.assertAlmostEqual(route_score["speech"], 1 - route_score["singing"], places=6)
        self.assertAlmostEqual(route_score["music"], 0.4, places=6)

    def test_fits_mlp_head_that_separates_synthetic_classes(self) -> None:
        features = np.asarray([
            [0.01, 0.01],
            [0.01, 0.90],
            [0.90, 0.01],
            [0.90, 0.90],
        ] * 8, dtype=np.float32)
        labels = np.asarray([0, 1, 1, 0] * 8, dtype=np.float32)

        projection = fit_mlp_head(features, labels, hidden_units=8, epochs=160)
        predictions = np.asarray([
            apply_mlp_projection(row, projection) >= 0.5
            for row in features
        ])

        self.assertGreaterEqual(np.mean(predictions == labels), 0.95)


if __name__ == "__main__":
    unittest.main()
