#!/usr/bin/env python3
"""Real-weight cancellation/reuse check for the GGUF bridge; no synthetic model."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import ctypes as C
import json
from pathlib import Path
from threading import Event

from compare_wemm import Native, normalize, prepare


def main():
    from PIL import Image
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", required=True)
    parser.add_argument("--models", type=Path, required=True)
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    native = Native(args.library, args.models, json.loads(args.profile.read_text()))
    native.lib.vw_gguf_cancellation_cancel.argtypes = [C.c_void_p]
    try:
        image = prepare(Image.open(args.image))
        expected = native.embed(image)
        started = Event()
        def run():
            started.set()
            return native.embed(image)
        with ThreadPoolExecutor(max_workers=1) as executor:
            task = executor.submit(run)
            if not started.wait(timeout=5):
                raise AssertionError("Native operation did not start")
            native.lib.vw_gguf_cancellation_cancel(native.token)
            try:
                task.result(timeout=120)
            except RuntimeError as error:
                if "status 2" not in str(error):
                    raise
            else:
                raise AssertionError("Cancelled inference returned a vector")
        native.lib.vw_gguf_cancellation_free(native.token)
        native.token = native.lib.vw_gguf_cancellation_create()
        actual = native.embed(image)
        cosine = sum(a*b for a, b in zip(normalize(expected), normalize(actual)))
        if cosine < 0.999:
            raise AssertionError("Context state leaked across cancellation")
        print(json.dumps({"cancelled_vector_suppressed": True, "runtime_reused_after_draining": True, "cosine_after_cancel": cosine}))
    finally:
        native.close()


if __name__ == "__main__":
    main()
