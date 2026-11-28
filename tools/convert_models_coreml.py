#!/usr/bin/env python3
"""Convert the actual ComfyEmbeddings ONNX weights and measure Core ML parity.

Modern coremltools has no ONNX frontend. This tool specializes ONNX, bridges it
through TorchScript (onnx2torch), then converts to a float32 Core ML ML Program.
macOS is REQUIRED to verify predictions. Linux can prepare unverified packages;
the iOS runner refuses them until `--verify-only` succeeds on macOS.
"""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import platform
import shutil
import sys

PROFILES = {
    "siglip": ("siglip/onnx/vision_model_quantized.onnx", 224, "siglip-base-patch16-224"),
    "dino": ("dinov2/onnx/model.onnx", 672, "dinov2-base"),
    "ccip": ("ccip/onnx/model_feat.onnx", 384, "ccip-caformer_b36-24"),
    "danbooru": ("danbooru/model.onnx", 448, "wd14-danbooru"),
}


def preprocess(path, role, size):
    import numpy as np
    from PIL import Image, ImageOps
    with Image.open(path) as source:
        if role == "danbooru":
            source.draft("RGB", (size, size))
        image = ImageOps.exif_transpose(source).convert("RGB")
    if role == "danbooru":
        side = max(image.size)
        padded = Image.new("RGB", (side, side), (255, 255, 255))
        padded.paste(image, ((side - image.width) // 2, (side - image.height) // 2))
        image = padded
    values = np.asarray(image.resize((size, size), Image.Resampling.LANCZOS), dtype=np.float32)
    if role == "danbooru":
        return values[None, ..., ::-1].copy()
    mean, std = {
        "siglip": ([.5] * 3, [.5] * 3),
        "dino": ([.485, .456, .406], [.229, .224, .225]),
        "ccip": ([.48145466, .4578275, .40821073], [.26862954, .26130258, .27577711]),
    }[role]
    values = (values / 255 - np.asarray(mean, dtype=np.float32)) / np.asarray(std, dtype=np.float32)
    return values.transpose(2, 0, 1)[None].copy()


def choose_output(outputs, role):
    import numpy as np
    arrays = [np.asarray(x, dtype=np.float32).reshape(-1) for x in outputs]
    if role == "dino":
        return len(arrays) - 1, arrays[-1][:768]
    if role == "danbooru":
        return 0, arrays[0]
    limit = 10000 if role == "siglip" else 2000
    return next((i, x) for i, x in enumerate(arrays) if x.size < limit)


def cosine(a, b):
    import numpy as np
    a, b = np.asarray(a, dtype=np.float64).flatten(), np.asarray(b, dtype=np.float64).flatten()
    if a.shape != b.shape or not np.isfinite(a).all() or not np.isfinite(b).all():
        raise ValueError("Parity output shapes/nonfinite values mismatch")
    norm = np.linalg.norm(a) * np.linalg.norm(b)
    if norm == 0:
        raise ValueError("Parity cannot certify zero vectors")
    return float(np.dot(a, b) / norm)


def check_parity(reference, actual, role):
    import numpy as np
    similarity = cosine(reference, actual)
    if similarity < .999:
        raise ValueError(f"Cosine parity {similarity:.9f} < 0.999")
    error = float(np.max(np.abs(np.asarray(reference) - np.asarray(actual))))
    # Cosine alone can hide a uniform probability offset in the tagger.
    if role == "danbooru" and error > .001:
        raise ValueError(f"Tag probability max error {error:.9f} > 0.001")
    return {"cosine": similarity, "max_abs_error": error}


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def convert_one(args, role):
    import numpy as np
    import onnxruntime as ort
    import coremltools as ct
    relative, size, model_id = PROFILES[role]
    onnx_path = args.models_root / relative
    destination = args.output / role
    destination.mkdir(parents=True, exist_ok=True)
    manifest_path = destination / "manifest.json"
    # Revoke an old certificate before touching any package or attempting parity.
    if manifest_path.exists():
        manifest_path.unlink()
    (destination / "parity.json").write_text(json.dumps({"schema": 1, "role": role, "verified": False, "status": "in_progress"}))
    session = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
    input_name = session.get_inputs()[0].name
    if len(session.get_inputs()) != 1:
        raise ValueError("Only single-input image models are supported")
    arrays = [preprocess(path, role, size) for path in args.images]
    references = [choose_output(session.run(None, {input_name: array}), role) for array in arrays]
    output_index = references[0][0]
    if role != "danbooru" and any(x.size != 768 for _, x in references):
        raise ValueError("Embedding must contain exactly 768 dimensions")
    labels = None
    if role == "danbooru":
        with open(args.models_root / "danbooru/selected_tags.csv", newline="", encoding="utf-8") as stream:
            labels = [{"name": row["name"], "category": int(row["category"])} for row in csv.DictReader(stream)]
        if len(labels) != references[0][1].size:
            raise ValueError("Danbooru label count does not match ONNX output")
    if role == "siglip":
        config = json.loads((args.models_root / "siglip/preprocessor_config.json").read_text())
        if config["size"] != {"height": 224, "width": 224}:
            raise ValueError("This runtime requires the ComfyEmbeddings SigLIP 224px profile")
    package = destination / "model.mlpackage"
    bridge_report = []
    if not args.verify_only:
        from coreml_bridge import trace_onnx
        import torch
        traced = trace_onnx(onnx_path, role, list(arrays[0].shape), arrays[0], output_index)
        with torch.no_grad():
            for array, (_, reference) in zip(arrays, references):
                actual = traced(torch.from_numpy(array)).numpy()
                similarity = cosine(reference, actual)
                error = float(np.max(np.abs(reference - actual)))
                bridge_report.append({"cosine": similarity, "max_abs_error": error,
                                      "passes_threshold": similarity >= .999 and (role != "danbooru" or error <= .001)})
                if not bridge_report[-1]["passes_threshold"]:
                    print(f"{role}: bridge cosine={similarity:.9f}; final Core ML parity is still REQUIRED", file=sys.stderr)
        # Keep intermediate attention/quantized accumulations in FP32 as well as
        # the input/output tensors: FP16 can overflow even with float32 I/O.
        converted = ct.convert(traced, source="pytorch", convert_to="mlprogram",
            inputs=[ct.TensorType(name="image_tensor", shape=arrays[0].shape, dtype=np.float32)],
            outputs=[ct.TensorType(name="result", dtype=np.float32)],
            compute_precision=ct.precision.FLOAT32, minimum_deployment_target=ct.target.iOS18,
            skip_model_load=True)
        if package.exists():
            shutil.rmtree(package)
        converted.save(str(package))
    report = {"schema": 1, "role": role, "onnx_sha256": sha256(onnx_path),
              "images": [{"sha256": sha256(p)} for p in args.images], "bridge": bridge_report,
              "compute_precision": "existing_package" if args.verify_only else "FLOAT32", "platform": platform.platform(),
              "onnxruntime_version": ort.__version__, "coremltools_version": ct.__version__,
              "coreml": [], "verified": False}
    (destination / "parity.json").write_text(json.dumps(report, indent=2) + "\n")
    if platform.system() != "Darwin":
        print(f"{role}: package prepared, UNVERIFIED; copy to macOS and run --verify-only", file=sys.stderr)
        return False
    model = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.ALL)
    for array, (_, reference) in zip(arrays, references):
        actual = model.predict({"image_tensor": array})["result"]
        # Preserve the measurement even when this image fails the certificate.
        report["coreml"].append({"cosine": cosine(reference, actual),
                                  "max_abs_error": float(np.max(np.abs(reference - actual)))})
        (destination / "parity.json").write_text(json.dumps(report, indent=2) + "\n")
        check_parity(reference, actual, role)
    report["verified"] = True
    report["minimum_cosine"] = min(x["cosine"] for x in report["coreml"])
    # JSON names match Swift's manifest schema, separate from snake-case HTTP.
    manifest = {"schema": 1, "role": role, "modelID": model_id, "input": "image_tensor",
                "output": "result", "size": size, "labels": labels,
                "parityCosine": min(1.0, report["minimum_cosine"])}
    (destination / "parity.json").write_text(json.dumps(report, indent=2) + "\n")
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    if args.compile:
        # Compiled models are platform-specific; copy the mlpackage for iPhone.
        import subprocess
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(destination)], check=True)
    print(f"{role}: VERIFIED cosine >= {report['minimum_cosine']:.9f}")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--models-root", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=Path("build/coreml-models"))
    parser.add_argument("--models", nargs="+", choices=PROFILES, default=list(PROFILES))
    parser.add_argument("--images", nargs="+", type=Path, required=True,
                        help="At least 3 representative images: include JPEG/PNG, orientation and non-square images")
    parser.add_argument("--verify-only", action="store_true", help="Verify prepared mlpackages on macOS")
    parser.add_argument("--debug", action="store_true", help="Print conversion tracebacks")
    parser.add_argument("--compile", action="store_true", help="Also compile for the current macOS platform, not for deployment to iPhone")
    args = parser.parse_args()
    if len(args.images) < 3 or len(set(args.images)) < 3:
        parser.error("Supply at least 3 distinct representative images")
    if len({sha256(path) for path in args.images}) < 3:
        parser.error("Representative images must have distinct contents")
    if args.verify_only and platform.system() != "Darwin":
        parser.error("--verify-only requires macOS Core ML prediction")
    # Isolate framework/graph caches per role; never accumulate multi-GB models
    # in one Python process when converting the complete set.
    if len(args.models) > 1:
        import subprocess
        ok = True
        for role in args.models:
            command = [sys.executable, str(Path(__file__).resolve()), "--models-root", str(args.models_root),
                       "--output", str(args.output), "--models", role, "--images", *map(str, args.images)]
            if args.verify_only:
                command.append("--verify-only")
            if args.compile:
                command.append("--compile")
            if args.debug:
                command.append("--debug")
            ok = subprocess.run(command, check=False).returncode == 0 and ok
        return 0 if ok else 1
    ok = True
    for role in args.models:
        try:
            ok = convert_one(args, role) and ok
        except Exception as error:
            print(f"{role}: FAILED: {error}", file=sys.stderr)
            if args.debug:
                import traceback
                traceback.print_exc()
            destination = args.output / role
            destination.mkdir(parents=True, exist_ok=True)
            (destination / "manifest.json").unlink(missing_ok=True)
            report_path = destination / "parity.json"
            try:
                report = json.loads(report_path.read_text())
            except (OSError, ValueError):
                report = {"schema": 1, "role": role}
            report.update(verified=False, error=str(error))
            report_path.write_text(json.dumps(report, indent=2) + "\n")
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
