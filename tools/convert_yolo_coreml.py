#!/usr/bin/env python3
"""Reproducible, isolated YOLO11 detection export and Linux parity gate.

Run with the Core ML Python and --export-python pointing at Ultralytics Python.
Config holds checkpoints and per-role image paths; no personal paths in source.
Linux success means simulation parity ONLY, never a Core ML certificate.
"""
import argparse
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROLES = ('yolo11n', 'vehicle_full', 'plate_full3')


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def write_json(path, value):
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + '\n')
    temporary.replace(path)


def versions(names):
    return {name: importlib.metadata.version(name) for name in names}


def iou(box, boxes):
    import numpy as np
    intersection = np.maximum(0, np.minimum(box[2:], boxes[:, 2:]) - np.maximum(box[:2], boxes[:, :2])).prod(1)
    area = np.maximum(0, box[2:] - box[:2]).prod()
    areas = np.maximum(0, boxes[:, 2:] - boxes[:, :2]).prod(1)
    return intersection / np.maximum(area + areas - intersection, 1e-12)


def decode(raw, classes):
    """Single-label, class-aware NMS, stable score order, at most 300 detections.

    Coordinates stay in 640x640 letterbox space for every backend (no rounding).
    """
    import numpy as np
    raw = np.asarray(raw, dtype=np.float32)
    if raw.shape != (1, classes + 4, 8400) or not np.isfinite(raw).all():
        raise ValueError(f'Invalid raw output: {raw.shape}, expected (1,{classes + 4},8400), finite')
    predictions = raw[0].T
    ids = predictions[:, 4:].argmax(1)
    scores = predictions[np.arange(8400), ids + 4]
    selected = np.flatnonzero(scores > .25)
    xywh = predictions[selected, :4]
    boxes = np.concatenate((xywh[:, :2] - xywh[:, 2:] / 2, xywh[:, :2] + xywh[:, 2:] / 2), 1)
    ids, scores = ids[selected], scores[selected]
    order = np.argsort(-scores, kind='stable')
    keep = []
    while order.size and len(keep) < 300:
        index = order[0]
        keep.append(index)
        rest = order[1:]
        order = rest[(ids[rest] != ids[index]) | (iou(boxes[index], boxes[rest]) <= .45)]
    return np.column_stack((boxes[keep], scores[keep], ids[keep])).astype(float)


def compare(reference, actual):
    """Maximum bipartite matching with class/IoU/score gate on every edge.

    Extra/missing detections fail; empty images cannot certify a dataset alone.
    """
    import numpy as np
    edges = []
    for ref in reference:
        overlaps = iou(ref[:4], actual[:, :4])
        valid = (actual[:, 5] == ref[5]) & (overlaps >= .98) & (np.abs(actual[:, 4] - ref[4]) <= .02)
        edges.append(sorted(np.flatnonzero(valid), key=lambda j: -overlaps[j]))
    assigned = {}

    def visit(index, seen):
        for candidate in edges[index]:
            candidate = int(candidate)
            if candidate in seen:
                continue
            seen.add(candidate)
            if candidate not in assigned or visit(assigned[candidate], seen):
                assigned[candidate] = index
                return True
        return False

    for index in range(len(reference)):
        visit(index, set())
    pairs = []
    for candidate, index in sorted(assigned.items()):
        pairs.append({'reference_index': index, 'actual_index': candidate,
                      'iou': float(iou(reference[index, :4], actual[candidate:candidate + 1, :4])[0]),
                      'confidence_delta': float(abs(reference[index, 4] - actual[candidate, 4])),
                      'class_id': int(reference[index, 5])})
    # Diagnose residual same-class boxes separately; rejected pairs never turn the gate green.
    remaining_ref = set(range(len(reference))) - set(assigned.values())
    remaining_actual = set(range(len(actual))) - set(assigned)
    candidates = []
    for index in remaining_ref:
        for candidate in remaining_actual:
            if reference[index, 5] == actual[candidate, 5]:
                overlap = float(iou(reference[index, :4], actual[candidate:candidate + 1, :4])[0])
                if overlap > 0:
                    candidates.append((overlap, index, candidate))
    rejected = []
    for overlap, index, candidate in sorted(candidates, reverse=True):
        if index in remaining_ref and candidate in remaining_actual:
            rejected.append({'reference_index': index, 'actual_index': candidate, 'iou': overlap,
                             'confidence_delta': float(abs(reference[index, 4] - actual[candidate, 4])),
                             'class_id': int(reference[index, 5])})
            remaining_ref.remove(index)
            remaining_actual.remove(candidate)
    return {'passed': len(pairs) == len(reference) == len(actual), 'matched': len(pairs),
            'missing': len(reference) - len(pairs), 'extra': len(actual) - len(pairs), 'pairs': pairs,
            'rejected_correspondences': rejected, 'unpaired_reference': sorted(remaining_ref),
            'unpaired_actual': sorted(remaining_actual)}


def export_stage(item, destination):
    import onnx
    import onnxslim
    import numpy as np
    import torch
    from ultralytics import YOLO
    from ultralytics.data.augment import LetterBox
    from PIL import Image, ImageOps
    torch.set_num_threads(2)
    torch.manual_seed(0)
    checkpoint = Path(item['checkpoint']).expanduser().resolve()
    # Ultralytics exports beside the checkpoint: copy into build, never alter source.
    staged = destination / 'checkpoint.pt'
    shutil.copyfile(checkpoint, staged)
    model = YOLO(str(staged), task='detect')
    names = model.names
    names = [names[i] for i in range(len(names))] if isinstance(names, dict) else list(names)
    if model.task != 'detect':
        raise ValueError('Only detection checkpoints are allowed')
    model.export(format='onnx', imgsz=640, opset=17, simplify=True, nms=False,
                 dynamic=False, batch=1, half=False, device='cpu')
    # Ultralytics catches simplifier errors; enforce simplification here as a hard gate.
    simplified = onnxslim.slim(onnx.load(destination / 'checkpoint.onnx'))
    onnx.checker.check_model(simplified)
    onnx.save(simplified, destination / 'model.onnx')
    (destination / 'checkpoint.onnx').unlink()
    # Reload independent, unfused PyTorch FP32 reference, without export flags.
    reference = YOLO(str(staged), task='detect').model.float().eval()
    arrays = {}
    images = []
    seen = set()
    with torch.inference_mode():
        for index, path in enumerate(item['images']):
            path = Path(path).expanduser().resolve()
            digest = sha256(path)
            if digest in seen:
                raise ValueError('Duplicate image contents')
            seen.add(digest)
            with Image.open(path) as image:
                rgb = np.asarray(ImageOps.exif_transpose(image).convert('RGB'))
            # cv2 interpolation/padding, identical tensor supplied to all backends.
            rgb = LetterBox((640, 640), auto=False, scaleup=True, stride=32)(image=rgb)
            values = np.ascontiguousarray(rgb.transpose(2, 0, 1)[None], dtype=np.float32) / 255
            raw = reference(torch.from_numpy(values))
            raw = raw[0] if isinstance(raw, (tuple, list)) else raw
            arrays[f'input_{index}'] = values
            arrays[f'reference_{index}'] = raw.numpy()
            decode(raw.numpy(), len(names))
            images.append({'name': path.name, 'sha256': digest, 'source_group': item.get('source_groups', {}).get(str(path), 'unspecified')})
    np.savez_compressed(destination / 'fixtures.npz', **arrays)
    write_json(destination / 'export.json', {'class_names': names, 'checkpoint_sha256': sha256(checkpoint),
               'images': images, 'converter_sha256': sha256(Path(__file__)), 'versions': versions(['ultralytics', 'torch', 'onnx', 'onnxslim', 'numpy', 'opencv-python', 'Pillow']),
               'simplification_enforced': True, 'export': {'imgsz': 640, 'opset': 17, 'simplify': True, 'nms': False, 'batch': 1, 'half': False, 'dynamic': False}})
    staged.unlink()


def convert_stage(role, destination):
    import numpy as np
    import torch
    import onnx
    import onnxruntime as ort
    import coremltools as ct
    from onnx2torch import convert
    torch.set_num_threads(2)
    torch.manual_seed(0)
    export = json.loads((destination / 'export.json').read_text())
    classes = len(export['class_names'])
    graph = onnx.load(destination / 'model.onnx')
    onnx.checker.check_model(graph)
    if any(node.op_type == 'NonMaxSuppression' for node in graph.graph.node):
        raise ValueError('Unexpected embedded NMS')
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    session = ort.InferenceSession(str(destination / 'model.onnx'), options, providers=['CPUExecutionProvider'])
    assert len(session.get_inputs()) == len(session.get_outputs()) == 1
    assert session.get_inputs()[0].shape == [1, 3, 640, 640]
    assert session.get_outputs()[0].shape == [1, 4 + classes, 8400]
    bridge = convert(graph).eval()
    fixtures = np.load(destination / 'fixtures.npz')
    example = torch.from_numpy(fixtures['input_0'].copy())
    with torch.inference_mode():
        traced = torch.jit.freeze(torch.jit.trace(bridge, example, check_trace=False, strict=False))
    package = destination / 'model.mlpackage'
    if package.exists():
        shutil.rmtree(package)
    converted = ct.convert(traced, source='pytorch', convert_to='mlprogram',
        inputs=[ct.TensorType(name='image_tensor', shape=(1, 3, 640, 640), dtype=np.float32)],
        outputs=[ct.TensorType(name='detections', dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS18, compute_precision=ct.precision.FLOAT16,
        skip_model_load=True)
    converted.save(str(package))
    spec = ct.models.MLModel(str(package), skip_model_load=True).get_spec()
    signature = {'input': list(spec.description.input[0].type.multiArrayType.shape),
                 'output': list(spec.description.output[0].type.multiArrayType.shape),
                 'input_dtype': int(spec.description.input[0].type.multiArrayType.dataType),
                 'output_dtype': int(spec.description.output[0].type.multiArrayType.dataType),
                 'specification_version': spec.specificationVersion, 'type': spec.WhichOneof('Type')}
    assert signature['input'] == [1, 3, 640, 640] and signature['output'] == [1, 4 + classes, 8400]
    assert signature['type'] == 'mlProgram' and signature['specification_version'] == int(ct.target.iOS18)
    report = {'schema': 1, 'role': role, 'status': 'in_progress', 'simulation_passed': False,
              'coreml_verified': False, 'thresholds': {'confidence': .25, 'nms_iou': .45, 'match_iou': .98, 'max_confidence_delta': .02},
              'matching': 'class-aware maximum bipartite, all post-NMS detections, max_det=300',
              'summary_metrics': 'accepted pairs plus residual same-class positive-IoU greedy diagnostic pairs; diagnostic pairs never pass gate',
              'coordinate_space': '640x640 letterbox pixels', 'signature': signature,
              'versions': versions(['torch', 'coremltools', 'onnx', 'onnxruntime', 'onnx2torch', 'numpy']),
              'export': export, 'images': [], 'pending': ['macOS MLModel.predict parity on identical tensors',
                  'iPhone ImageIO decode/EXIF/letterbox parity on real images', 'iPhone CPU/GPU/ANE numerical parity, memory and latency']}
    backends = ['onnx_fp32', 'onnx2torch_fp32', 'onnx2torch_fp16', 'torchscript_fp32']
    # Float16 simulation deliberately separate from Core ML MIL precision passes.
    half_bridge = convert(graph).eval().half()
    with torch.inference_mode():
        for index, image in enumerate(export['images']):
            values = fixtures[f'input_{index}']
            ref_raw = fixtures[f'reference_{index}']
            reference = decode(ref_raw, classes)
            tensor = torch.from_numpy(values.copy())
            outputs = [session.run(None, {session.get_inputs()[0].name: values})[0],
                       bridge(tensor).numpy(), half_bridge(tensor.half()).float().numpy(), traced(tensor).numpy()]
            entry = {**image, 'reference_detections': reference.tolist(), 'backends': {}}
            for backend, raw in zip(backends, outputs):
                actual = decode(raw, classes)
                entry['backends'][backend] = {**compare(reference, actual), 'detections': actual.tolist(),
                    'raw_max_abs_error': float(np.max(np.abs(ref_raw.astype(float) - raw.astype(float))))}
            report['images'].append(entry)
            write_json(destination / 'parity_report.json', report)
    summary = {}
    for backend in backends:
        results = [image['backends'][backend] for image in report['images']]
        accepted = [pair for result in results for pair in result['pairs']]
        rejected = [pair for result in results for pair in result['rejected_correspondences']]
        pairs = accepted + rejected
        summary[backend] = {'passed': bool(pairs) and all(result['passed'] for result in results),
            'matched': len(accepted), 'rejected_correspondences': len(rejected), 'missing': sum(x['missing'] for x in results), 'extra': sum(x['extra'] for x in results),
            'mean_iou': float(np.mean([p['iou'] for p in pairs])) if pairs else None,
            'min_iou': min((p['iou'] for p in pairs), default=None),
            'max_confidence_delta': max((p['confidence_delta'] for p in pairs), default=None)}
    report['summary'] = summary
    report['simulation_passed'] = all(s['passed'] for s in summary.values())
    report['status'] = 'simulation_passed_coreml_pending' if report['simulation_passed'] else 'simulation_failed'
    artifacts = {p.relative_to(destination).as_posix(): sha256(p) for p in sorted(package.rglob('*')) if p.is_file()}
    for name in ['model.onnx', 'fixtures.npz', 'export.json']:
        artifacts[name] = sha256(destination / name)
    # Directory digest is SHA256 of canonical sorted relative-file->SHA256 JSON.
    package_hash = hashlib.sha256(json.dumps({k: v for k, v in artifacts.items() if k.startswith('model.mlpackage/')}, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    metadata = {'schema': 1, 'role': role, 'input_size': [640, 640], 'input_shape': [1, 3, 640, 640],
                'output_shape': [1, 4 + classes, 8400], 'class_names': export['class_names'], 'nms_embedded': False,
                'input_name': 'image_tensor', 'output_name': 'detections', 'format': 'mlprogram', 'compute_precision': 'FLOAT16',
                'minimum_deployment_target': 'iOS18', 'io_dtype': 'float32', 'coreml_verified': False,
                'preprocess': {'exif_transpose': True, 'color': 'RGB', 'layout': 'NCHW', 'range': [0, 1],
                    'scale': 1 / 255, 'letterbox': {'size': [640, 640], 'auto': False, 'scaleup': True,
                    'center': True, 'padding': 114, 'interpolation': 'OpenCV INTER_LINEAR', 'rounding': 'Ultralytics LetterBox 8.3.243'}},
                'postprocess': report['thresholds'], 'checkpoint_sha256': export['checkpoint_sha256'],
                'artifact_sha256': artifacts, 'package_sha256': package_hash,
                'package_digest_algorithm': 'SHA256(sorted relative file SHA256 map, JSON separators comma/colon)',
                'package_bytes': sum(p.stat().st_size for p in package.rglob('*') if p.is_file())}
    report['artifact_sha256'] = artifacts
    report['package_sha256'] = package_hash
    write_json(destination / 'labels.json', export['class_names'])
    write_json(destination / 'parity_report.json', report)
    metadata['labels_sha256'] = sha256(destination / 'labels.json')
    metadata['parity_report_sha256'] = sha256(destination / 'parity_report.json')
    metadata['simulation_passed'] = report['simulation_passed']
    metadata['converter_sha256'] = sha256(Path(__file__))
    write_json(destination / 'metadata.json', metadata)
    print(role, json.dumps(summary), flush=True)
    return report['simulation_passed']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True, help='JSON role -> checkpoint, images (at least 3 distinct contents)')
    parser.add_argument('--output', type=Path, default=Path('build/coreml-models'))
    parser.add_argument('--export-python', type=Path, required=True)
    parser.add_argument('--export-pythonpath', type=Path, help='Optional dependency overlay, e.g. onnx/onnxslim')
    parser.add_argument('--roles', choices=ROLES, nargs='+', default=list(ROLES))
    parser.add_argument('--stage', choices=['all', 'export', 'convert'], default='all', help=argparse.SUPPRESS)
    args = parser.parse_args()
    config = json.loads(args.config.read_text())
    success = True
    for role in args.roles:
        destination = args.output.resolve() / role
        destination.mkdir(parents=True, exist_ok=True)
        report_path = destination / 'parity_report.json'
        for stale in ('metadata.json', 'labels.json'):
            (destination / stale).unlink(missing_ok=True)
        write_json(report_path, {'role': role, 'status': 'in_progress', 'simulation_passed': False, 'coreml_verified': False})
        try:
            if len(config[role]['images']) < 3:
                raise ValueError('At least three representative images required per role')
            if args.stage == 'export':
                export_stage(config[role], destination)
                continue
            if args.stage == 'all':
                (destination / 'ultralytics-config').mkdir(exist_ok=True)
                env = dict(os.environ, YOLO_CONFIG_DIR=str(destination / 'ultralytics-config'), YOLO_AUTOINSTALL='false')
                if args.export_pythonpath:
                    env['PYTHONPATH'] = str(args.export_pythonpath.resolve())
                subprocess.run([str(args.export_python.expanduser()), str(Path(__file__).resolve()), '--config', str(args.config.resolve()),
                    '--output', str(args.output.resolve()), '--export-python', str(args.export_python), '--roles', role, '--stage', 'export'], check=True, env=env)
                # Separate processes per graph release caches and isolate both environments.
                result = subprocess.run([sys.executable, str(Path(__file__).resolve()), '--config', str(args.config.resolve()),
                    '--output', str(args.output.resolve()), '--export-python', str(args.export_python), '--roles', role, '--stage', 'convert'])
                success = result.returncode == 0 and success
            else:
                success = convert_stage(role, destination) and success
        except Exception as error:
            import traceback
            traceback.print_exc()
            try:
                report = json.loads(report_path.read_text())
            except (ValueError, OSError):
                report = {'role': role}
            report.update(status='failed', simulation_passed=False, coreml_verified=False, error=str(error))
            write_json(report_path, report)
            success = False
    return 0 if success else 1


if __name__ == '__main__':
    sys.exit(main())
