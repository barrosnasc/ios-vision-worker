#!/usr/bin/env python3
"""Generate synthetic YOLO-shaped models in the XCTest bundle ONLY.

No checkpoint weights, download, or production certification. macOS checks real
Core ML predictions against the independent constant-plus-mean reference.
"""
import json
from pathlib import Path
import platform
import sys


def generate(root):
    import numpy as np
    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    from convert_yolo_coreml import compare, decode
    for role, labels in [('yolo11n', [f'fixture_coco_{i}' for i in range(80)]),
                         ('vehicle_full', ['car', 'motorcycle', 'bus', 'truck']), ('plate_full3', ['plate'])]:
        folder = root / role
        folder.mkdir(parents=True, exist_ok=True)
        raw = np.zeros((1, 4 + len(labels), 8400), dtype=np.float32)
        raw[0, :4, 0] = [320, 320, 160, 80]
        raw[0, 4, 0] = .9
        raw[0, :4, 1] = [320, 320, 160, 80]
        raw[0, 4, 1] = .8  # NMS must suppress this duplicate.

        @mb.program(input_specs=[mb.TensorSpec(shape=(1, 3, 640, 640))], opset_version=ct.target.iOS18)
        def program(image_tensor):
            mean = mb.reduce_mean(x=image_tensor, axes=[0, 1, 2, 3], keep_dims=False)
            offset = mb.mul(x=mean, y=np.float32(.00001))
            return mb.add(x=offset, y=raw, name='detections')

        model = ct.convert(program, convert_to='mlprogram', minimum_deployment_target=ct.target.iOS18,
                           compute_precision=ct.precision.FLOAT16,
                           outputs=[ct.TensorType(name='detections', dtype=np.float32)], skip_model_load=True)
        model.save(str(folder / 'model.mlpackage'))
        if platform.system() == 'Darwin':
            loaded = ct.models.MLModel(str(folder / 'model.mlpackage'), compute_units=ct.ComputeUnit.CPU_ONLY)
            for seed in range(3):
                array = np.random.default_rng(seed).random((1, 3, 640, 640), dtype=np.float32)
                expected = raw + array.mean() * np.float32(.00001)
                result = compare(decode(expected, len(labels)), decode(loaded.predict({'image_tensor': array})['detections'], len(labels)))
                if not result['passed']:
                    raise ValueError(f'Test-only Core ML fixture parity failed: {role}: {result}')
        metadata = dict(schema=1, role=role, input_size=[640, 640], input_shape=[1, 3, 640, 640],
                        output_shape=list(raw.shape), class_names=labels, nms_embedded=False,
                        input_name='image_tensor', output_name='detections', format='mlprogram', compute_precision='FLOAT16',
                        minimum_deployment_target='iOS18', io_dtype='float32', coreml_verified=False, simulation_passed=True,
                        test_only=True)
        (folder / 'metadata.json').write_text(json.dumps(metadata))
        (folder / 'labels.json').write_text(json.dumps(labels))


if __name__ == '__main__':
    generate(Path(sys.argv[1]))
