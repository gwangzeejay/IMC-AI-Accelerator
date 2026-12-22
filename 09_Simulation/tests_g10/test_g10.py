"""Fast checks of the G10 oracle and of the stored RTL/FPGA evidence.

These do not rerun RTL; use 10_Experiments/verify_g10_tile.py for that.
"""
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / '09_Simulation'), str(ROOT / '09_Simulation/g10')]
import tile_check as tc
from g4_reference import latest

G10 = ROOT / '10_Experiments/g10'
CURRENT = json.loads((G10 / 'CURRENT.json').read_text())


def load(kind, name):
    return json.loads((G10 / CURRENT[kind] / name).read_text())


class Oracle(unittest.TestCase):
    def test_layer_tiles_cover_every_output(self):
        tiles, golden = tc.layer_tiles(ROOT)
        rebuilt = np.full(golden.shape[1:], 999)
        for f in tiles:
            y, x, c = f.place
            rebuilt[y, x:x + 2, c:c + 16] = f.y[0, 0]
        np.testing.assert_array_equal(rebuilt, golden[0])

    def test_directed_images(self):
        fx = tc.model_tile(ROOT)
        with tempfile.TemporaryDirectory() as d:
            images = {n: m for n, m, _ in tc.initial_images(fx, d)}
        self.assertEqual(latest(images['two_slots'], fx.config)['offset'], 32)
        self.assertEqual(latest(images['corrupt_payload'], fx.config)['offset'], 16)
        for name in ('both_corrupt', 'foreign_model', 'foreign_input', 'foreign_descriptor'):
            self.assertIsNone(latest(images[name], fx.config), name)


class Evidence(unittest.TestCase):
    def test_sources_match_reports(self):
        for kind, name in (('rtl', 'report.json'), ('fpga', 'fpga.json'), ('mutants', 'mutants.json')):
            for path, digest in load(kind, name)['source_sha256'].items():
                if path.startswith(('04_RTL', '09_Simulation')):
                    self.assertEqual(hashlib.sha256((ROOT / path).read_bytes()).hexdigest(), digest, f'{kind}: {path}')

    def test_status(self):
        rtl = load('rtl', 'report.json')
        self.assertEqual((rtl['status'], rtl['quick']), ('PASS_G10_TILE_RTL', False))
        self.assertEqual(rtl['full_layer']['outputs_covered'], rtl['full_layer']['outputs'])
        rows = [json.loads(l) for l in (G10 / CURRENT['rtl'] / 'cases.jsonl').open()]
        self.assertEqual(len(rows), rtl['cases'])
        self.assertTrue(all(r['rejected'] == bool(r['expect']) for r in rows))
        self.assertFalse(load('mutants', 'mutants.json')['missed'])
        fpga = load('fpga', 'fpga.json')
        self.assertGreaterEqual(min(fpga['fmax_mhz_by_seed'].values()), fpga['target']['target_mhz'])
        self.assertIsNone(fpga['power_w'])


if __name__ == '__main__':
    unittest.main()
