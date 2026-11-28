#!/usr/bin/env python3
"""Generate small TEST ONLY Core ML/ONNX models and Pillow reference fixtures.

These weights exercise the real MLModel API, never represent a production model
and are copied only into the XCTest bundle. Requires macOS for measured parity.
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
    from convert_models_coreml import check_parity
    root.mkdir(parents=True, exist_ok=True)
    folder = root / "siglip"
    folder.mkdir(exist_ok=True)

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 3, 224, 224))], opset_version=ct.target.iOS18)
    def program(image_tensor):
        means = mb.reduce_mean(x=image_tensor, axes=[2, 3], keep_dims=False)
        shifted = mb.add(x=means, y=np.float32(2))
        return mb.reshape(x=mb.tile(x=shifted, reps=[1, 256]), shape=[768], name="result")

    graph = helper.make_graph([
        helper.make_node("ReduceMean", ["image_tensor"], ["means"], axes=[2, 3], keepdims=0),
        helper.make_node("Add", ["means", "bias"], ["shifted"]),
        helper.make_node("Tile", ["shifted", "reps"], ["tiled"]),
        helper.make_node("Reshape", ["tiled", "shape"], ["result"]),
    ], "test-only", [helper.make_tensor_value_info("image_tensor", TensorProto.FLOAT, [1, 3, 224, 224])],
        [helper.make_tensor_value_info("result", TensorProto.FLOAT, [768])], [
            helper.make_tensor("bias", TensorProto.FLOAT, [], [2]),
            helper.make_tensor("reps", TensorProto.INT64, [2], [1, 256]),
            helper.make_tensor("shape", TensorProto.INT64, [1], [768]),
        ])
    onnx = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 17)], ir_version=9)
    onnx_path = root / "fixture.onnx"
    save(onnx, onnx_path)
    converted = ct.convert(program, convert_to="mlprogram", compute_precision=ct.precision.FLOAT32,
                           minimum_deployment_target=ct.target.iOS18)
    converted.save(str(folder / "model.mlpackage"))
    session = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
    reports = []
    for seed in range(3):
        array = np.random.default_rng(seed).random((1, 3, 224, 224), dtype=np.float32)
        reports.append(check_parity(session.run(None, {"image_tensor": array})[0],
                                    converted.predict({"image_tensor": array})["result"], "siglip"))
    (folder / "manifest.json").write_text(json.dumps({"schema": 1, "role": "siglip", "modelID": "siglip-base-patch16-224",
        "size": 224, "input": "image_tensor", "output": "result", "labels": None,
        "parityCosine": min(1., min(x["cosine"] for x in reports))}))
    (root / "parity.json").write_text(json.dumps(reports))
    # Pillow pixel references verify rounding, up/downsampling and odd dimensions.
    cases = []
    for w, h, ow, oh in [(7, 5, 3, 2), (3, 2, 8, 9), (8, 9, 8, 2), (17, 11, 4, 7)]:
        pixels = np.random.default_rng(w + h).integers(0, 256, (h, w, 3), dtype=np.uint8)
        resized = np.asarray(Image.fromarray(pixels).resize((ow, oh), Image.Resampling.LANCZOS))
        cases.append({"width": w, "height": h, "outWidth": ow, "outHeight": oh,
                      "pixels": pixels.flatten().tolist(), "expected": resized.flatten().tolist()})
    (root / "resize.json").write_text(json.dumps(cases))
    onnx_path.unlink() # do not place reference backend weights into XCTest resources


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
