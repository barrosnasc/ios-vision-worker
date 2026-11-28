#!/usr/bin/env python3
"""Generate TEST ONLY Core ML/ONNX weights and Pillow pixel fixtures on macOS.

The tiny networks exercise the real MLModel API, never represent production
models and are included only in the XCTest bundle. Parity is actually measured.
"""
import json
from pathlib import Path
import sys


def generate(root):
    import numpy as np
    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    from onnx import helper, TensorProto, save
    import onnxruntime as ort
    from PIL import Image
    from convert_models_coreml import PROFILES, check_parity
    root.mkdir(parents=True, exist_ok=True)
    for role, (_, size, model_id) in PROFILES.items():
        folder = root / role
        folder.mkdir(exist_ok=True)
        tagger = role == "danbooru"
        shape = (1, size, size, 3) if tagger else (1, 3, size, size)
        labels = [{"name": name, "category": category} for name, category in
                  [("general", 9), ("sensitive", 9), ("questionable", 9), ("explicit", 9),
                   ("blue_hair", 0), ("character_name", 4)]] if tagger else None
        nodes, initializers = [], []
        if tagger:
            @mb.program(input_specs=[mb.TensorSpec(shape=shape)], opset_version=ct.target.iOS18)
            def program(image_tensor):
                mean = mb.reduce_mean(x=image_tensor, axes=[0, 1, 2, 3], keep_dims=False)
                offset = mb.mul(x=mean, y=np.float32(.0001))
                return mb.add(x=offset, y=np.array([.8, .1, .05, .05, .9, .95], dtype=np.float32), name="result")
            axes, count = [0, 1, 2, 3], 6
            nodes = [helper.make_node("ReduceMean", ["image_tensor"], ["mean"], axes=axes, keepdims=0),
                     helper.make_node("Mul", ["mean", "scale"], ["offset"]),
                     helper.make_node("Add", ["offset", "scores"], ["result"])]
            initializers = [helper.make_tensor("scale", TensorProto.FLOAT, [], [.0001]),
                            helper.make_tensor("scores", TensorProto.FLOAT, [6], [.8, .1, .05, .05, .9, .95])]
        else:
            @mb.program(input_specs=[mb.TensorSpec(shape=shape)], opset_version=ct.target.iOS18)
            def program(image_tensor):
                means = mb.reduce_mean(x=image_tensor, axes=[2, 3], keep_dims=False)
                shifted = mb.add(x=means, y=np.float32(2))
                return mb.reshape(x=mb.tile(x=shifted, reps=[1, 256]), shape=[768], name="result")
            count = 768
            nodes = [helper.make_node("ReduceMean", ["image_tensor"], ["means"], axes=[2, 3], keepdims=0),
                     helper.make_node("Add", ["means", "bias"], ["shifted"]),
                     helper.make_node("Tile", ["shifted", "reps"], ["tiled"]),
                     helper.make_node("Reshape", ["tiled", "shape"], ["result"])]
            initializers = [helper.make_tensor("bias", TensorProto.FLOAT, [], [2]),
                            helper.make_tensor("reps", TensorProto.INT64, [2], [1, 256]),
                            helper.make_tensor("shape", TensorProto.INT64, [1], [768])]
        graph = helper.make_graph(nodes, "test-only", [helper.make_tensor_value_info("image_tensor", TensorProto.FLOAT, shape)],
                                  [helper.make_tensor_value_info("result", TensorProto.FLOAT, [count])], initializers)
        reference = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 17)], ir_version=9)
        onnx_path = folder / "fixture.onnx"
        save(reference, onnx_path)
        converted = ct.convert(program, convert_to="mlprogram", compute_precision=ct.precision.FLOAT32,
                               minimum_deployment_target=ct.target.iOS18)
        converted.save(str(folder / "model.mlpackage"))
        session = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
        reports = []
        for seed in range(3):
            array = np.random.default_rng(seed).random(shape, dtype=np.float32)
            reports.append(check_parity(session.run(None, {"image_tensor": array})[0],
                                        converted.predict({"image_tensor": array})["result"], role))
        (folder / "manifest.json").write_text(json.dumps({"schema": 1, "role": role, "modelID": model_id,
            "size": size, "input": "image_tensor", "output": "result", "labels": labels,
            "parityCosine": min(1., min(x["cosine"] for x in reports))}))
        (folder / "parity.json").write_text(json.dumps(reports))
        onnx_path.unlink()
    rgb = np.random.default_rng(13).integers(0, 256, (7, 13, 3), dtype=np.uint8)
    Image.fromarray(rgb).save(root / "rgb.png")
    (root / "rgb.json").write_text(json.dumps(rgb.flatten().tolist()))
    cases = []
    for w, h, ow, oh in [(7, 5, 3, 2), (3, 2, 8, 9), (8, 9, 8, 2), (17, 11, 4, 7)]:
        pixels = np.random.default_rng(w + h).integers(0, 256, (h, w, 3), dtype=np.uint8)
        resized = np.asarray(Image.fromarray(pixels).resize((ow, oh), Image.Resampling.LANCZOS))
        cases.append({"width": w, "height": h, "outWidth": ow, "outHeight": oh,
                      "pixels": pixels.flatten().tolist(), "expected": resized.flatten().tolist()})
    (root / "resize.json").write_text(json.dumps(cases))


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
