from __future__ import annotations

import argparse
import importlib
import sys
from pathlib import Path


def load_tensorflow_yamnet(source: Path, weights: Path):
    source = source.resolve()
    sys.path.insert(0, str(source))
    try:
        params_module = importlib.import_module("params")
        yamnet_module = importlib.import_module("yamnet")
        frames_model = yamnet_module.yamnet_frames_model(
            params_module.Params(tflite_compatible=True)
        )
        frames_model.load_weights(str(weights.resolve()))
        return frames_model
    finally:
        sys.path.remove(str(source))


def convert_yamnet(source: Path, weights: Path, output: Path) -> None:
    import coremltools as ct
    import numpy as np
    import tensorflow as tf

    frames_model = load_tensorflow_yamnet(source, weights)

    @tf.function(input_signature=[
        tf.TensorSpec(shape=(15_360,), dtype=tf.float32, name="waveform")
    ])
    def fixed_window(waveform):
        scores, embeddings, _ = frames_model(waveform, training=False)
        return (
            tf.identity(scores[0], name="scores"),
            tf.identity(embeddings[0], name="embedding"),
        )

    model = ct.convert(
        [fixed_window.get_concrete_function()],
        source="tensorflow",
        convert_to="mlprogram",
        inputs=[ct.TensorType(
            name="waveform",
            shape=(15_360,),
            dtype=np.float32,
        )],
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT32,
    )
    spec = model.get_spec()
    output_names_by_count = {
        output.type.multiArrayType.shape[0]: output.name
        for output in spec.description.output
    }
    for count, name in ((521, "scores"), (1_024, "embedding")):
        original_name = output_names_by_count.get(count)
        if original_name is None:
            raise ValueError(f"converted YAMNet is missing its {count}-value output")
        ct.utils.rename_feature(
            spec,
            original_name,
            name,
            rename_inputs=False,
            rename_outputs=True,
        )
    model = ct.models.MLModel(spec, weights_dir=model.weights_dir)
    model.author = "TensorFlow YAMNet authors; converted by STS Live"
    model.license = "Apache-2.0"
    model.short_description = (
        "YAMNet AudioSet scores and transfer embedding for one 0.96-second 16 kHz window"
    )
    output.parent.mkdir(parents=True, exist_ok=True)
    model.save(str(output))


def main() -> None:
    parser = argparse.ArgumentParser(prog="yamnet-conversion")
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--weights", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    arguments = parser.parse_args()
    convert_yamnet(arguments.source, arguments.weights, arguments.output)


if __name__ == "__main__":
    main()
