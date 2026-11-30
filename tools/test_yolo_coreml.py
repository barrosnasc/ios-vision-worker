"""Detection gate regression tests; no model downloads or Core ML runtime."""
import unittest
import numpy as np
from convert_yolo_coreml import compare, decode


class DetectionParityTests(unittest.TestCase):
    def test_nms_is_class_aware(self):
        raw = np.zeros((1, 6, 8400), dtype=np.float32)
        raw[0, :4, :3] = np.array([[100, 100, 100], [100, 100, 100], [20, 20, 20], [20, 20, 20]])
        raw[0, 4, :2] = [.9, .8]
        raw[0, 5, 2] = .7
        result = decode(raw, 2)
        self.assertEqual(result.shape, (2, 6))
        self.assertEqual(result[:, 5].tolist(), [0, 1])
        np.testing.assert_array_equal(result[0, :4], [90, 90, 110, 110])

    def test_order_does_not_matter(self):
        ref = np.array([[0, 0, 100, 100, .9, 0], [200, 200, 300, 300, .8, 1]])
        result = compare(ref, ref[::-1])
        self.assertTrue(result['passed'])
        self.assertEqual(result['matched'], 2)

    def test_failures_and_boundaries(self):
        ref = np.array([[0, 0, 100, 100, .9, 0]])
        self.assertTrue(compare(ref, ref.copy())['passed'])
        for column, value in [(0, 10), (4, .87), (5, 1)]:
            actual = ref.copy()
            actual[0, column] = value
            self.assertFalse(compare(ref, actual)['passed'])
        self.assertFalse(compare(ref, np.empty((0, 6)))['passed'])
        self.assertFalse(compare(ref, np.concatenate([ref, ref]))['passed'])

    def test_failed_pair_remains_visible(self):
        ref = np.array([[0, 0, 100, 100, .9, 0]])
        actual = np.array([[3, 0, 103, 100, .9, 0]])
        result = compare(ref, actual)
        self.assertFalse(result['passed'])
        self.assertEqual(result['matched'], 0)
        self.assertEqual(len(result['rejected_correspondences']), 1)
        self.assertLess(result['rejected_correspondences'][0]['iou'], .98)

    def test_invalid_raw(self):
        with self.assertRaises(ValueError):
            decode(np.zeros((1, 5, 10)), 1)
        raw = np.zeros((1, 5, 8400))
        raw[0, 0, 0] = np.nan
        with self.assertRaises(ValueError):
            decode(raw, 1)

    def test_augmenting_path(self):
        # Both references overlap both candidates: assignment must be one-to-one.
        ref = np.array([[0, 0, 100, 100, .9, 0], [0, 0, 100, 100, .91, 0]])
        self.assertTrue(compare(ref, ref[::-1])['passed'])


if __name__ == '__main__':
    unittest.main()
