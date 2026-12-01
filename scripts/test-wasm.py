#!/usr/bin/env python3
"""Exercise the real Wasm binaries without the Apple SDK (pip install wasmtime==51.0.0)."""
import argparse
import json
from pathlib import Path
import unittest
import wasmtime

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('directory', type=Path, help='Output directory from scripts/build-wasm.sh')
args = parser.parse_args()
ENGINE = wasmtime.Engine()


def invoke(name, export, payload):
    module = wasmtime.Module.from_file(ENGINE, str(args.directory / f'{name}.wasm'))
    assert not module.imports, 'Examples must not import host functions or WASI'
    store = wasmtime.Store(ENGINE)
    exports = wasmtime.Instance(store, module, []).exports(store)
    data = json.dumps(payload, ensure_ascii=False).encode()
    assert len(data) <= 16384
    ptr = exports['alloc'](store, len(data))
    assert ptr > 0
    exports['memory'].write(store, data, ptr)
    packed = exports[export](store, ptr, len(data)) & ((1 << 64) - 1)
    offset, size = packed >> 32, packed & 0xffffffff
    assert 0 < size <= (4096 if name == 'analyze' else 8192)
    assert exports['memory'].data_len(store) <= 4 * 1048576
    return json.loads(exports['memory'].read(store, offset, offset + size))


def fixture():
    image = {'width': 4000, 'height': 3000, 'frame_count': 2, 'orientation': 6,
             'format': 'public.jpeg', 'input_bytes': 1024, 'has_alpha': False, 'bit_depth': 8}
    analysis = invoke('analyze', 'analyze_metadata', image)
    request = {'content_type': 'image/jpeg', 'input_bytes': 1024, 'mode': 'metadata',
               'wait_ms': 5, 'max_budget_ms': 250, 'analysis_module': 'analyze.wasm'}
    return {'state': 'busy', 'app_version': '0.2.0 (8)', 'sleep_mode': False,
            'endpoint': '192.0.2.10:8085', 'ipv4': '192.0.2.10', 'port': 8085,
            'available_memory_mb': 1200, 'thermal_state': 'nominal', 'queue_depth': 2,
            'avg_ms': 15, 'estimated_ms': 16.2, 'latency_samples': 3,
            'jobs': [{'job_id': f'JOB{i}', 'state': 'running' if i == 0 else 'queued',
                      'queue_order': i, 'queue_wait_ms': i * 10, 'request': request} for i in range(3)],
            'recent_accesses': [{'job_id': f'ACCESS{i}', 'input_bytes': 1024, 'width': 4000, 'height': 3000,
                                 'image': image, 'analysis': analysis, 'request': request, 'state': 'completed',
                                 'result': 'analyzed', 'duration_ms': i + .5,
                                 'wasm_modules': ['wait.wasm', 'analyze.wasm'], 'wasm_status': 'analyzed'} for i in range(8)],
            'usage_series': [{'elapsed_s': i * 2, 'usage_percent': i * 100 / 29,
                              'latency_ms': None if i % 2 else i, 'available_memory_mb': 1200,
                              'queue_depth': 0} for i in range(30)]}


class WasmContracts(unittest.TestCase):
    def test_host_oled_additions_remain_compatible_with_existing_hud(self):
        payload = fixture()
        payload['model_observation'] = {'slot_metrics': {
            'switches': 4, 'cold_loads': 5, 'last_cold_load_ms': 12.5}}
        payload['cancellation_requests'] = 2
        payload['yolo_models'] = [{'role': 'yolo11n', 'installed': True,
                                   'coreml_verified': False, 'class_names': ['car']}]
        # Sleep, images, preferences and catalogue are host UI. Old modules may
        # ignore additive metadata; they must still render every normal panel.
        for page in ['overview', 'queue', 'accesses', 'metadata', 'usage', 'network']:
            payload['ui_page'] = page
            for sleep in [False, True]:
                payload['sleep_mode'] = sleep
                result = invoke('ui', 'render_ui', payload)
                self.assertLessEqual(len(result.get('sections', [])), 4)
                self.assertLessEqual(sum(len(s.get('rows', [])) for s in result.get('sections', [])), 8)


    def test_analysis_all_exif_orientations_and_determinism(self):
        for orientation in range(1, 9):
            image = {'width': 4000, 'height': 3000, 'frame_count': 1, 'orientation': orientation}
            result = invoke('analyze', 'analyze_metadata', image)
            self.assertEqual(result, invoke('analyze', 'analyze_metadata', image))
            self.assertEqual(result['pixel_count'], 12000000)
            self.assertEqual(result['aspect_ratio'], '3:4' if orientation >= 5 else '4:3')
            self.assertFalse(result['pixels_sampled'])

    def test_analysis_invalid_values(self):
        for image in [{}, {'width': 0, 'height': 1, 'frame_count': 1},
                      {'width': 1, 'height': 1, 'frame_count': 1, 'orientation': 9}]:
            self.assertIn('error', invoke('analyze', 'analyze_metadata', image))

    def test_all_hud_pages_bounds_and_backward_compatibility(self):
        for page in ['overview', 'queue', 'accesses', 'metadata', 'usage', 'network', 'unknown']:
            for base in [{}, fixture()]:
                for index in [-1, 0, 1, 7, 999]:
                    with self.subTest(page=page, index=index, empty=not base):
                        result = invoke('ui', 'render_ui', {**base, 'ui_page': page, 'access_page': index})
                        self.assertEqual(result['typography']['title']['design'], 'monospaced')
                        self.assertEqual(result['typography']['title']['weight'], 'light')
                        sections = result['sections']
                        rows = [row for section in sections for row in section['rows']]
                        self.assertLessEqual(len(sections), 4)
                        self.assertLessEqual(len(rows), 8)
                        for row in rows:
                            self.assertLessEqual(len(row['label']), 80)
                            self.assertLessEqual(len(row['value']), 80)
                            self.assertIn(row['tone'], ['normal', 'accent', 'muted', 'warning'])

    def test_every_metadata_record_and_telemetry_are_visible(self):
        base = fixture()
        for index in range(8):
            result = invoke('ui', 'render_ui', {**base, 'ui_page': 'metadata', 'access_page': index})
            self.assertEqual(result['hud_version'], 2)
            self.assertEqual(result['sections'][0]['rows'][0]['value'], f'ACCESS{7-index}')
            text = json.dumps(result)
            for value in ['public.jpeg', 'image/jpeg', 'multi-frame', 'analyze.wasm']:
                self.assertIn(value, text)
        usage = invoke('ui', 'render_ui', {**base, 'ui_page': 'usage'})
        rows = {row['label']: row['value'] for section in usage['sections'] for row in section['rows']}
        self.assertEqual(rows['Média geral · 3 amostras'], '15.0 ms')
        self.assertEqual(len(rows['Ocupação']), 30)
        self.assertEqual(rows['Ocupação'][-1], '█')
        self.assertIn('·', rows['Latência'])

    def test_thumbnail_telemetry_keeps_slot_and_layout_bounds(self):
        base = fixture()
        base['thumbnails_generated'] = 7
        base['active_model'] = 'dino'
        base['recent_accesses'][-1].update(thumbnail_ms=9, thumbnail_bytes=18420,
            profile='dino+thumbnail', executed_models=['dino'],
            cache_events=[{'model': 'dino', 'disposition': 'reused'}])
        overview = invoke('ui', 'render_ui', base)
        rows = {row['label']: row['value'] for section in overview['sections'] for row in section['rows']}
        self.assertTrue(rows['Recusas / JXL gerados'].endswith('/ 7'))
        result = invoke('ui', 'render_ui', {**base, 'ui_page': 'metadata'})
        rows = {row['label']: row['value'] for section in result['sections'] for row in section['rows']}
        self.assertIn('9.0 ms', rows['Thumbnail JXL'])
        self.assertEqual(rows['Cache'], 'dino: reutilizado')
        self.assertEqual(len(rows), 8)
        self.assertNotIn('data_base64', json.dumps(result))

    def test_unicode_and_escaped_request_text(self):
        base = fixture()
        base['recent_accesses'][-1]['request']['content_type'] = '"\\\ná🚀' * 30
        result = invoke('ui', 'render_ui', {**base, 'ui_page': 'metadata'})
        for section in result['sections']:
            for row in section['rows']:
                self.assertLessEqual(len(row['value']), 80)

    def test_abi_rejects_out_of_bounds_input(self):
        for name, entry in [('analyze', 'analyze_metadata'), ('ui', 'render_ui')]:
            module = wasmtime.Module.from_file(ENGINE, str(args.directory / f'{name}.wasm'))
            store = wasmtime.Store(ENGINE)
            exports = wasmtime.Instance(store, module, []).exports(store)
            self.assertEqual(exports['alloc'](store, 16385), 0)
            self.assertEqual(exports[entry](store, 2147483647, 10), 0)
            self.assertEqual(exports[entry](store, 0, 10), 0)


unittest.main(argv=['test-wasm.py'], verbosity=2)
