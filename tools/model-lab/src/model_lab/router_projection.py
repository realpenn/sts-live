from __future__ import annotations

import hashlib
import json
import math
from pathlib import Path
from typing import Any

import numpy as np


MINIMUM_SCORE = 1e-7
PROJECTION_PARAMETER_FIELDS = (
    "feature_means",
    "feature_standard_deviations",
    "hidden_weights",
    "hidden_biases",
    "output_weights",
)


def export_projection_resource(
    projection: dict[str, Any],
    weights_path: Path,
    metadata_path: Path,
) -> None:
    feature_indices = projection.get("feature_indices")
    if feature_indices != list(range(len(feature_indices or []))):
        raise ValueError("router projection resource requires sequential features")
    feature_count = len(feature_indices)
    hidden_units = int(projection["hidden_units"])
    expected_counts = {
        "feature_means": feature_count,
        "feature_standard_deviations": feature_count,
        "hidden_weights": feature_count * hidden_units,
        "hidden_biases": hidden_units,
        "output_weights": hidden_units,
    }
    arrays: list[np.ndarray] = []
    for field in PROJECTION_PARAMETER_FIELDS:
        values = np.asarray(projection[field], dtype="<f4")
        if values.size != expected_counts[field]:
            raise ValueError(f"router projection {field} count does not match")
        arrays.append(values)
    arrays.append(np.asarray([projection["output_bias"]], dtype="<f4"))
    payload = np.concatenate(arrays).tobytes()
    weights_path.parent.mkdir(parents=True, exist_ok=True)
    metadata_path.parent.mkdir(parents=True, exist_ok=True)
    weights_path.write_bytes(payload)
    metadata = {
        key: value
        for key, value in projection.items()
        if key not in {*PROJECTION_PARAMETER_FIELDS, "feature_indices", "output_bias"}
    }
    metadata.update({
        "feature_count": feature_count,
        "weights_resource": {
            "filename": weights_path.name,
            "format": "little_endian_float32",
            "float_count": len(payload) // 4,
            "sha256": hashlib.sha256(payload).hexdigest(),
        },
    })
    metadata_path.write_text(
        json.dumps(metadata, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def load_projection_resource(metadata_path: Path) -> dict[str, Any]:
    metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
    resource = metadata.get("weights_resource")
    if not isinstance(resource, dict) or resource.get("format") != "little_endian_float32":
        raise ValueError("router projection resource metadata is invalid")
    payload = (metadata_path.parent / resource["filename"]).read_bytes()
    if hashlib.sha256(payload).hexdigest() != resource.get("sha256"):
        raise ValueError("router projection resource checksum does not match")
    values = np.frombuffer(payload, dtype="<f4")
    if values.size != resource.get("float_count"):
        raise ValueError("router projection resource length does not match")
    feature_count = int(metadata["feature_count"])
    hidden_units = int(metadata["hidden_units"])
    counts = (
        feature_count,
        feature_count,
        feature_count * hidden_units,
        hidden_units,
        hidden_units,
    )
    projection = {
        key: value
        for key, value in metadata.items()
        if key not in {"feature_count", "weights_resource"}
    }
    projection["feature_indices"] = list(range(feature_count))
    offset = 0
    for field, count in zip(PROJECTION_PARAMETER_FIELDS, counts, strict=True):
        projection[field] = [float(value) for value in values[offset : offset + count]]
        offset += count
    if offset + 1 != values.size:
        raise ValueError("router projection resource parameter counts do not match")
    projection["output_bias"] = float(values[offset])
    return projection


def balanced_sample_weights(
    labels: np.ndarray[Any, np.dtype[np.float32]],
    groups: np.ndarray | None = None,
    group_multipliers: dict[str, float] | None = None,
) -> np.ndarray[Any, np.dtype[np.float32]]:
    if labels.ndim != 1 or labels.size == 0:
        raise ValueError("router projection labels must be a non-empty vector")
    if groups is not None and (groups.ndim != 1 or groups.size != labels.size):
        raise ValueError("router projection groups must match the labels")
    if group_multipliers is not None and groups is None:
        raise ValueError("router projection group multipliers require groups")
    if group_multipliers is not None and any(
        multiplier <= 0 for multiplier in group_multipliers.values()
    ):
        raise ValueError("router projection group multipliers must be positive")
    weights = np.zeros(labels.size, dtype=np.float32)
    classes = np.unique(labels)
    if group_multipliers is not None:
        for label in classes:
            class_mask = labels == label
            for group in np.unique(groups[class_mask]):
                weights[class_mask & (groups == group)] = group_multipliers.get(
                    str(group),
                    1.0,
                )
            weights[class_mask] *= (
                labels.size / classes.size / weights[class_mask].sum()
            )
        return weights
    for label in classes:
        class_mask = labels == label
        class_groups = (
            np.unique(groups[class_mask])
            if groups is not None
            else np.asarray(["all"])
        )
        group_budget = labels.size / (classes.size * class_groups.size)
        for group in class_groups:
            group_mask = class_mask if groups is None else class_mask & (groups == group)
            weights[group_mask] = group_budget / np.count_nonzero(group_mask)
    return weights


def _transformed(
    features: np.ndarray[Any, np.dtype[np.float32]],
    feature_transform: str = "natural_log_clamp_1e-7",
) -> np.ndarray:
    if feature_transform == "natural_log_clamp_1e-7":
        return np.log(np.clip(features, MINIMUM_SCORE, 1.0)).astype(np.float32)
    if feature_transform == "identity":
        return features.astype(np.float32)
    raise ValueError(f"unsupported router projection transform: {feature_transform}")


def _fit_weights(
    normalized: np.ndarray,
    labels: np.ndarray,
    epochs: int,
) -> tuple[np.ndarray, float]:
    import tensorflow as tf
    import tf_keras

    tf_keras.backend.clear_session()
    tf_keras.utils.set_random_seed(0)
    try:
        tf.config.experimental.enable_op_determinism()
    except RuntimeError:
        pass
    model = tf_keras.Sequential([
        tf_keras.layers.Input(shape=(normalized.shape[1],)),
        tf_keras.layers.Dense(
            1,
            activation="sigmoid",
            kernel_initializer="zeros",
            bias_initializer="zeros",
            kernel_regularizer=tf_keras.regularizers.l2(1e-4),
        ),
    ])
    model.compile(
        optimizer=tf_keras.optimizers.legacy.Adam(learning_rate=0.03),
        loss=tf_keras.losses.BinaryCrossentropy(),
    )
    sample_weights = balanced_sample_weights(labels)
    model.fit(
        normalized,
        labels,
        sample_weight=sample_weights,
        epochs=epochs,
        batch_size=min(2_048, labels.size),
        shuffle=False,
        verbose=0,
    )
    weights, bias = model.layers[-1].get_weights()
    return weights[:, 0].astype(np.float64), float(bias[0])


def fit_linear_head(
    features: np.ndarray[Any, np.dtype[np.float32]],
    labels: np.ndarray[Any, np.dtype[np.float32]],
    maximum_features: int = 64,
    epochs: int = 80,
) -> dict[str, Any]:
    if features.ndim != 2 or features.shape[0] != labels.size:
        raise ValueError("router projection features and labels have incompatible shapes")
    if features.shape[0] == 0 or features.shape[1] == 0:
        raise ValueError("router projection training data is empty")
    if set(np.unique(labels).tolist()) != {0.0, 1.0}:
        raise ValueError("router projection training requires both binary classes")
    transformed = _transformed(features)
    means = transformed.mean(axis=0, dtype=np.float64)
    deviations = transformed.std(axis=0, dtype=np.float64)
    deviations = np.maximum(deviations, 1e-6)
    normalized = ((transformed - means) / deviations).astype(np.float32)
    full_weights, _ = _fit_weights(normalized, labels, epochs)
    feature_count = min(maximum_features, features.shape[1])
    selected = np.argsort(np.abs(full_weights))[-feature_count:]
    selected = np.sort(selected)
    selected_means = means[selected]
    selected_deviations = deviations[selected]
    selected_normalized = normalized[:, selected]
    weights, bias = _fit_weights(selected_normalized, labels, epochs)
    projection: dict[str, Any] = {
        "schema_version": 1,
        "kind": "yamnet_log_score_linear_head",
        "feature_transform": "natural_log_clamp_1e-7",
        "feature_indices": [int(index) for index in selected],
        "feature_means": [float(value) for value in selected_means],
        "feature_standard_deviations": [float(value) for value in selected_deviations],
        "weights": [float(value) for value in weights],
        "bias": bias,
    }
    probabilities = np.asarray([
        apply_projection(row, projection)
        for row in features
    ])
    projection["training"] = {
        "examples": int(labels.size),
        "negative_examples": int(np.count_nonzero(labels == 0)),
        "positive_examples": int(np.count_nonzero(labels == 1)),
        "balanced_accuracy": float(
            0.5 * np.mean(probabilities[labels == 0] < 0.5)
            + 0.5 * np.mean(probabilities[labels == 1] >= 0.5)
        ),
    }
    return projection


def fit_mlp_head(
    features: np.ndarray[Any, np.dtype[np.float32]],
    labels: np.ndarray[Any, np.dtype[np.float32]],
    sample_groups: np.ndarray | None = None,
    group_multipliers: dict[str, float] | None = None,
    feature_transform: str = "natural_log_clamp_1e-7",
    hidden_units: int = 32,
    epochs: int = 100,
) -> dict[str, Any]:
    if features.ndim != 2 or features.shape[0] != labels.size:
        raise ValueError("router projection features and labels have incompatible shapes")
    if features.shape[0] == 0 or features.shape[1] == 0:
        raise ValueError("router projection training data is empty")
    if set(np.unique(labels).tolist()) != {0.0, 1.0}:
        raise ValueError("router projection training requires both binary classes")
    if hidden_units <= 0:
        raise ValueError("router projection hidden unit count must be positive")

    import tensorflow as tf
    import tf_keras

    transformed = _transformed(features, feature_transform)
    means = transformed.mean(axis=0, dtype=np.float64)
    deviations = np.maximum(transformed.std(axis=0, dtype=np.float64), 1e-6)
    normalized = ((transformed - means) / deviations).astype(np.float32)
    tf_keras.backend.clear_session()
    tf_keras.utils.set_random_seed(0)
    try:
        tf.config.experimental.enable_op_determinism()
    except RuntimeError:
        pass
    model = tf_keras.Sequential([
        tf_keras.layers.Input(shape=(normalized.shape[1],)),
        tf_keras.layers.Dense(
            hidden_units,
            activation="relu",
            kernel_initializer=tf_keras.initializers.GlorotUniform(seed=0),
            bias_initializer="zeros",
            kernel_regularizer=tf_keras.regularizers.l2(1e-4),
        ),
        tf_keras.layers.Dense(
            1,
            activation="sigmoid",
            kernel_initializer=tf_keras.initializers.GlorotUniform(seed=1),
            bias_initializer="zeros",
            kernel_regularizer=tf_keras.regularizers.l2(1e-4),
        ),
    ])
    model.compile(
        optimizer=tf_keras.optimizers.legacy.Adam(learning_rate=0.01),
        loss=tf_keras.losses.BinaryCrossentropy(),
    )
    sample_weights = balanced_sample_weights(
        labels,
        sample_groups,
        group_multipliers=group_multipliers,
    )
    model.fit(
        normalized,
        labels,
        sample_weight=sample_weights,
        epochs=epochs,
        batch_size=min(2_048, labels.size),
        shuffle=False,
        verbose=0,
    )
    hidden_weights, hidden_biases = model.layers[-2].get_weights()
    output_weights, output_bias = model.layers[-1].get_weights()
    projection: dict[str, Any] = {
        "schema_version": 1,
        "kind": (
            "yamnet_embedding_mlp_head"
            if feature_transform == "identity"
            else "yamnet_log_score_mlp_head"
        ),
        "feature_transform": feature_transform,
        "feature_indices": list(range(features.shape[1])),
        "feature_means": [float(value) for value in means],
        "feature_standard_deviations": [float(value) for value in deviations],
        "hidden_units": hidden_units,
        "hidden_weights": [float(value) for value in hidden_weights.reshape(-1)],
        "hidden_biases": [float(value) for value in hidden_biases],
        "output_weights": [float(value) for value in output_weights[:, 0]],
        "output_bias": float(output_bias[0]),
    }
    probabilities = np.asarray([
        apply_mlp_projection(row, projection)
        for row in features
    ])
    projection["training"] = {
        "examples": int(labels.size),
        "negative_examples": int(np.count_nonzero(labels == 0)),
        "positive_examples": int(np.count_nonzero(labels == 1)),
        "weighting": (
            "class_balanced_with_source_group_multipliers"
            if group_multipliers is not None
            else "class_and_source_group_balanced"
            if sample_groups is not None
            else "class_balanced"
        ),
        "group_multipliers": group_multipliers or {},
        "balanced_accuracy": float(
            0.5 * np.mean(probabilities[labels == 0] < 0.5)
            + 0.5 * np.mean(probabilities[labels == 1] >= 0.5)
        ),
    }
    return projection


def apply_projection(
    scores: np.ndarray[Any, np.dtype[np.float32]],
    projection: dict[str, Any],
) -> float:
    if projection.get("kind") in {
        "yamnet_log_score_mlp_head",
        "yamnet_embedding_mlp_head",
    }:
        return apply_mlp_projection(scores, projection)
    indices = np.asarray(projection["feature_indices"], dtype=np.int64)
    if scores.ndim != 1 or scores.size <= int(indices.max(initial=-1)):
        raise ValueError("YAMNet score vector is incompatible with the route projection")
    values = _transformed(scores[indices], projection["feature_transform"])
    means = np.asarray(projection["feature_means"], dtype=np.float64)
    deviations = np.asarray(
        projection["feature_standard_deviations"],
        dtype=np.float64,
    )
    weights = np.asarray(projection["weights"], dtype=np.float64)
    if not (values.size == means.size == deviations.size == weights.size):
        raise ValueError("router projection parameter counts do not match")
    logit = float(np.dot((values - means) / deviations, weights) + projection["bias"])
    if logit >= 0:
        return 1 / (1 + math.exp(-logit))
    exponential = math.exp(logit)
    return exponential / (1 + exponential)


def apply_mlp_projection(
    scores: np.ndarray[Any, np.dtype[np.float32]],
    projection: dict[str, Any],
) -> float:
    indices = np.asarray(projection["feature_indices"], dtype=np.int64)
    if scores.ndim != 1 or scores.size <= int(indices.max(initial=-1)):
        raise ValueError("YAMNet score vector is incompatible with the route projection")
    values = _transformed(scores[indices], projection["feature_transform"])
    means = np.asarray(projection["feature_means"], dtype=np.float64)
    deviations = np.asarray(
        projection["feature_standard_deviations"],
        dtype=np.float64,
    )
    hidden_units = int(projection["hidden_units"])
    hidden_weights = np.asarray(projection["hidden_weights"], dtype=np.float64)
    hidden_biases = np.asarray(projection["hidden_biases"], dtype=np.float64)
    output_weights = np.asarray(projection["output_weights"], dtype=np.float64)
    if not (values.size == means.size == deviations.size):
        raise ValueError("router projection feature parameter counts do not match")
    if hidden_weights.size != values.size * hidden_units:
        raise ValueError("router projection hidden weight count does not match")
    if hidden_biases.size != hidden_units or output_weights.size != hidden_units:
        raise ValueError("router projection hidden parameter counts do not match")
    normalized = (values - means) / deviations
    hidden = np.maximum(
        normalized @ hidden_weights.reshape(values.size, hidden_units) + hidden_biases,
        0,
    )
    logit = float(hidden @ output_weights + projection["output_bias"])
    if logit >= 0:
        return 1 / (1 + math.exp(-logit))
    exponential = math.exp(logit)
    return exponential / (1 + exponential)


def project_route_score(
    scores: np.ndarray[Any, np.dtype[np.float32]],
    projection: dict[str, Any],
    projection_features: np.ndarray[Any, np.dtype[np.float32]] | None = None,
) -> dict[str, float]:
    singing = apply_projection(
        scores if projection_features is None else projection_features,
        projection,
    )
    return {
        "speech": 1 - singing,
        "singing": singing,
        "humming": 0.0,
        "music": float(scores[132]),
    }
