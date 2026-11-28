#!/usr/bin/env python3
import tempfile
import unittest
from pathlib import Path

import numpy as np
from PIL import Image, ImageOps
from convert_models_coreml import preprocess, choose_output, check_parity


class ConversionTests(unittest.TestCase):
    def test_backend_preprocessing_profiles(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "image.png"
            pixels = np.array([[[255, 128, 0], [30, 60, 90]]], dtype=np.uint8)
            Image.fromarray(pixels).save(path)
            for role, size, mean, std in [
                ("siglip", 224, [.5] * 3, [.5] * 3),
                ("dino", 672, [.485, .456, .406], [.229, .224, .225]),
                ("ccip", 384, [.48145466, .4578275, .40821073], [.26862954, .26130258, .27577711]),
            ]:
                image = ImageOps.exif_transpose(Image.open(path)).convert("RGB").resize((size, size), Image.Resampling.LANCZOS)
                expected = (np.array(image, dtype=np.float32) / 255 - np.array(mean, dtype=np.float32)) / np.array(std, dtype=np.float32)
                np.testing.assert_array_equal(preprocess(path, role, size), expected.transpose(2, 0, 1)[None])
            actual = preprocess(path, "danbooru", 448)
            self.assertEqual(actual.shape, (1, 448, 448, 3))
            self.assertEqual(actual.dtype, np.float32)
            self.assertGreater(float(actual.max()), 1)

    def test_output_selection_matches_python_backend(self):
        self.assertEqual(choose_output([np.ones((1, 196, 768)), np.ones((1, 768))], "siglip")[0], 1)
        index, vector = choose_output([np.arange(2305 * 768).reshape(1, 2305, 768)], "dino")
        self.assertEqual(index, 0)
        np.testing.assert_array_equal(vector, np.arange(768))
        self.assertEqual(choose_output([np.ones((1, 768))], "ccip")[1].size, 768)

    def test_parity_rejects_bad_values_and_probability_drift(self):
        vector = np.arange(1, 769, dtype=np.float32)
        self.assertGreaterEqual(check_parity(vector, vector, "siglip")["cosine"], .999)
        for invalid in [np.zeros(768), -vector, np.full(768, np.nan), np.ones(767)]:
            with self.assertRaises(ValueError):
                check_parity(vector, invalid, "siglip")
        with self.assertRaises(ValueError):
            check_parity(np.ones(100) * .3, np.ones(100) * .4, "danbooru")


if __name__ == "__main__":
    unittest.main()
