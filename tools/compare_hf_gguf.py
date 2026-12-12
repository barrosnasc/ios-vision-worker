#!/usr/bin/env python3
"""Compare local HF embedding checkpoints with a GGUF image-embedding server.

This compares complete image pipelines, not identical intermediate tensors.
Use reviewed, pinned checkpoint code. No weights or vectors are saved in reports.
Run in an isolated environment with checkpoint-compatible Transformers/PyTorch.
"""
import argparse
import base64
import gc
import hashlib
import io
import json
from pathlib import Path
import time

from compare_wemm import normalize, prepare, request


def main():
    import torch
    import transformers
    from transformers import AutoModel, AutoProcessor
    from PIL import Image
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, action="append", required=True)
    parser.add_argument("--reference", required=True)
    parser.add_argument("--device", default="cuda")
    parser.add_argument("--trust-remote-code", action="store_true")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("images", nargs="+", type=Path)
    args = parser.parse_args()
    props = request(args.reference.rstrip("/") + "/props")
    if not props.get("modalities", {}).get("vision"):
        raise ValueError("Reference has no vision projector")
    references = []
    for path in args.images:
        png = io.BytesIO()
        prepare(Image.open(path)).save(png, format="PNG")
        body = {"embd_normalize": -1, "input": {
            "prompt_string": "<|im_start|>user\n" + props["media_marker"] + "<|im_end|>",
            "multimodal_data": [base64.b64encode(png.getvalue()).decode()]}}
        references.append(normalize(request(args.reference.rstrip("/") + "/v1/embeddings", json.dumps(body).encode())["data"][0]["embedding"]))
    report = {"comparison": "complete_image_pipelines", "reference_model_file": Path(props["model_path"]).name,
              "torch": torch.__version__, "transformers": transformers.__version__,
              "device": torch.cuda.get_device_name(0) if args.device == "cuda" else args.device, "samples": [], "checkpoints": []}
    baseline = {}
    for checkpoint in args.checkpoint:
        directory = checkpoint.resolve()
        with (directory / "model.safetensors").open("rb") as weights:
            digest = hashlib.file_digest(weights, "sha256").hexdigest()
        report["checkpoints"].append({"name": directory.name, "sha256": digest,
            "revision": (directory / "REVISION").read_text().strip() if (directory / "REVISION").exists() else None})
        model, info = AutoModel.from_pretrained(directory, trust_remote_code=args.trust_remote_code,
            local_files_only=True, dtype=torch.bfloat16, attn_implementation="sdpa", output_loading_info=True)
        if any(info.get(k) for k in ["missing_keys", "unexpected_keys", "mismatched_keys", "error_msgs"]):
            raise ValueError("Incomplete checkpoint load: " + str(info))
        model = model.to(args.device).eval()
        processor = AutoProcessor.from_pretrained(directory, trust_remote_code=args.trust_remote_code, local_files_only=True)
        for index, (path, reference) in enumerate(zip(args.images, references)):
            start = time.monotonic()
            inputs = {k: v.to(args.device) for k, v in processor(image=str(path.resolve())).items()}
            with torch.inference_mode():
                actual = normalize(model(**inputs, dimension=1024).embeddings[0].float().cpu().tolist())
            sample = {"checkpoint": directory.name, "image_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                      "cosine_vs_gguf": sum(a*b for a, b in zip(actual, reference)),
                      "max_absolute_error": max(abs(a-b) for a, b in zip(actual, reference)),
                      "elapsed_s": time.monotonic() - start}
            if index in baseline:
                sample["cosine_vs_first_checkpoint"] = sum(a*b for a, b in zip(actual, baseline[index]))
            else:
                baseline[index] = actual
            report["samples"].append(sample)
            print(json.dumps(sample), flush=True)
        del model, processor, inputs
        gc.collect()
        if torch.cuda.is_available():
            torch.cuda.empty_cache()
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
