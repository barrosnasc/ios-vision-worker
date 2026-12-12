#!/usr/bin/env python3
"""Compare image embeddings against the pinned WeMM llama-server.

--native-library tests the exact app C++ bridge on a host before the Apple build.
--worker tests the real iPhone's POST /pipelines/run?steps=wemm.
Reports contain hashes/metrics only, never image pixels or embedding vectors.
"""
import argparse
import base64
import ctypes as C
import hashlib
import io
import json
import math
from pathlib import Path
import time
import urllib.request

MODEL_ID = "wemm-embedding-omni-0.9b-q8_0"


def request(url, body=None, content_type="application/json"):
    req = urllib.request.Request(url, data=body, headers={"Content-Type": content_type})
    with urllib.request.urlopen(req, timeout=600) as response:
        return json.load(response)


def prepare(image):
    from PIL import Image
    image = image.convert("RGB")
    w, h = image.size
    if max(w, h) / min(w, h) > 200:
        raise ValueError("Image aspect exceeds 200:1")
    tw, th = max(32, round(w / 32) * 32), max(32, round(h / 32) * 32)
    if tw * th > 8192 * 1024:
        scale = math.sqrt(w * h / (8192 * 1024))
        tw, th = max(32, math.floor(w / scale / 32) * 32), max(32, math.floor(h / scale / 32) * 32)
    elif tw * th < 64 * 1024:
        scale = math.sqrt(64 * 1024 / (w * h))
        tw, th = math.ceil(w * scale / 32) * 32, math.ceil(h * scale / 32) * 32
    return image.resize((tw, th), Image.Resampling.BICUBIC)


def normalize(values):
    if len(values) != 1024 or not all(math.isfinite(x) for x in values):
        raise ValueError("Expected 1024 finite components")
    norm = math.sqrt(sum(x * x for x in values))
    if not norm:
        raise ValueError("Zero embedding")
    return [x / norm for x in values]


class Options(C.Structure):
    _fields_ = [(name, C.c_uint32) for name in ["dimension", "context_tokens", "batch_tokens", "threads", "minimum_image_tokens", "maximum_image_tokens", "patch_multiple"]] + [("pooling", C.c_int32), ("metal", C.c_bool), ("add_special", C.c_bool), ("parse_special", C.c_bool)]


class Native:
    def __init__(self, library, models, profile):
        self.profile = profile
        self.lib = C.CDLL(str(Path(library).resolve()))
        self.lib.vw_gguf_cancellation_create.restype = C.c_void_p
        self.lib.vw_gguf_open.argtypes = [C.c_char_p, C.c_char_p, Options, C.c_void_p, C.c_char_p, C.c_size_t]
        self.lib.vw_gguf_open.restype = C.c_void_p
        self.lib.vw_gguf_image.argtypes = [C.c_void_p, C.c_void_p, C.c_uint32, C.c_uint32, C.c_char_p, C.POINTER(C.c_float), C.c_size_t, C.c_void_p, C.c_char_p, C.c_size_t]
        self.lib.vw_gguf_free.argtypes = [C.c_void_p]
        self.lib.vw_gguf_cancellation_free.argtypes = [C.c_void_p]
        self.token = self.lib.vw_gguf_cancellation_create()
        self.error = C.create_string_buffer(512)
        base = Path(models)
        pre = profile["preprocessing"]
        options = Options(profile["dimension"], profile["context_tokens"], profile["batch_tokens"], profile["threads"], pre["minimum_tokens"], pre["maximum_tokens"], pre["patch_multiple"], ["last", "mean", "cls"].index(profile["pooling"]), profile["compute"] == "metal", profile["add_special"], profile["parse_special"])
        files = {f["purpose"]: f["name"] for f in profile["files"]}
        self.runtime = self.lib.vw_gguf_open(str(base / files["language"]).encode(), str(base / files["vision"]).encode(), options, self.token, self.error, 512)
        if not self.runtime:
            self.close()
            raise RuntimeError(self.error.value.decode())

    def embed(self, image):
        values = (C.c_float * 1024)()
        status = self.lib.vw_gguf_image(self.runtime, image.tobytes(), *image.size, self.profile["prompt"].encode(), values, 1024, self.token, self.error, 512)
        if status:
            raise RuntimeError(self.error.value.decode() or f"WeMM status {status}")
        return normalize(list(values))

    def close(self):
        if getattr(self, "runtime", None):
            self.lib.vw_gguf_free(self.runtime)
            self.runtime = None
        if self.token:
            self.lib.vw_gguf_cancellation_free(self.token)
            self.token = None


def main():
    from PIL import Image
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("--worker")
    destination.add_argument("--native-library")
    parser.add_argument("--models", type=Path)
    parser.add_argument("--profile", type=Path, default=Path(__file__).parent / "models/wemm/profile.json")
    parser.add_argument("--reference", default="http://127.0.0.1:8091")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--minimum-cosine", type=float, default=0.999)
    parser.add_argument("images", nargs="+", type=Path)
    args = parser.parse_args()
    if args.native_library and args.models is None:
        parser.error("--models is required with --native-library")
    props = request(args.reference.rstrip("/") + "/props")
    if Path(props.get("model_path", "")).name != "language-Q8_0.gguf" or not props.get("modalities", {}).get("vision"):
        raise ValueError("Reference must serve official Q8_0 with vision")
    marker = props["media_marker"]
    native = Native(args.native_library, args.models, json.loads(args.profile.read_text())) if args.native_library else None
    report = {"model": MODEL_ID, "target": "host_bridge" if native else "iphone", "minimum_cosine": args.minimum_cosine, "samples": []}
    try:
        for path in args.images:
            data = path.read_bytes()
            prepared = prepare(Image.open(io.BytesIO(data)))
            png = io.BytesIO()
            prepared.save(png, format="PNG")
            payload = {"model": MODEL_ID, "embd_normalize": -1, "input": {
                "prompt_string": "<|im_start|>user\n" + marker + "<|im_end|>",
                "multimodal_data": [base64.b64encode(png.getvalue()).decode()]}}
            reference = normalize(request(args.reference.rstrip("/") + "/v1/embeddings", json.dumps(payload).encode())["data"][0]["embedding"])
            start = time.monotonic()
            metrics = None
            if native:
                actual = native.embed(prepared)
            else:
                response = request(args.worker.rstrip("/") + "/pipelines/run?steps=wemm", data, "application/octet-stream")
                result = response["embeddings"]["wemm"]
                if result["model"] != MODEL_ID or response["executed_models"] != ["wemm"]:
                    raise ValueError("Worker model identity mismatch")
                actual = normalize(result["vector"])
                metrics = response.get("metrics")
            cosine = sum(x * y for x, y in zip(reference, actual))
            sample = {"image_sha256": hashlib.sha256(data).hexdigest(), "prepared_size": prepared.size,
                      "cosine": cosine, "max_absolute_error": max(abs(x-y) for x, y in zip(reference, actual)),
                      "elapsed_s": time.monotonic() - start, "metrics": metrics,
                      "passed": cosine >= args.minimum_cosine}
            report["samples"].append(sample)
            print(json.dumps(sample), flush=True)
    finally:
        if native:
            native.close()
        report["passed"] = len(report["samples"]) == len(args.images) and all(x["passed"] for x in report["samples"])
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
    if not report["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
