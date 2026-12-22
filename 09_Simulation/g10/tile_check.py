"""Fixtures and an independent trace checker for the integrated DW-PW tile.

Expected NVM bytes come from the G4 Python codec applied to golden tensors;
nothing expected is taken from RTL output.
"""
from collections import deque
import hashlib
import json
from pathlib import Path
import random
import sys
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from g4_reference import identity_bytes, latest, commit_transactions
from recap.integer import depthwise, pointwise, pw_accumulate, quantize_multiplier

SLOT = 512
CI = 64


class Fixture:
    def __init__(self, name, a, dw, pw, ids):
        self.name, self.a, self.dw, self.pw = name, a, dw, pw
        z = depthwise(a['x'], a['wd'], a['bd'], dw)
        y = pointwise(z, a['wp'], a['bp'], pw)
        self.z, self.y = z, y
        self.pixels, self.co = z.shape[1] * z.shape[2], y.shape[-1]
        self.config = dict(slot_bytes=SLOT, z_bytes=z.nbytes, ps_bytes=4 * y.size, out_bytes=y.nbytes,
                           identity=[i.hex() for i in ids])
        # Golden partial sums after every prefix, one input channel at a time.
        ps = np.broadcast_to(a['bp'], y.shape).copy().astype(np.int32)
        self.ps = {0: ps.astype('<i4').tobytes()}
        for c in range(CI):
            ps = pw_accumulate(z, a['wp'], ps, c, c + 1, pw['input_zero_point'])
            self.ps[c + 1] = ps.astype('<i4').tobytes()
        self.arrays = dict(z=z.tobytes(), ps=self.ps, output=y.tobytes())

    def write(self, base):
        d = Path(base) / self.name
        d.mkdir(parents=True)

        def put(n, arr, bits):
            m = (1 << bits) - 1
            (d / (n + '.hex')).write_text(''.join(f'{int(v) & m:0{bits // 4}x}\n' for v in np.asarray(arr).reshape(-1)))
        for n in ('x', 'wd', 'wp'):
            put(n, self.a[n], 8)
        for n in ('bd', 'bp'):
            put(n, self.a[n], 32)
        for n, q in (('d', self.dw), ('p', self.pw)):
            put(n + 'm', q['multipliers'], 32)
            put(n + 's', q['shifts'], 32)
        put('ids', list(bytes.fromhex(''.join(self.config['identity']))), 8)
        put('cfg', [sum((q[k] & 255) << (8 * i) for i, k in enumerate(
            ('input_zero_point', 'output_zero_point', 'activation_min', 'activation_max'))) for q in (self.dw, self.pw)], 32)


def model_tile(root):
    path = json.loads((root / '10_Experiments/g3/descriptors/catalog.json').read_text())['catalog']['h1w2_co16']['jobs'][0]['path']
    src = root / '10_Experiments/g3/descriptors' / path
    spec = json.loads(src.with_suffix('.json').read_text())
    with np.load(src, allow_pickle=False) as f:
        a = {k: f[k].copy() for k in f.files}
    fx = Fixture('model', a, spec['dw'], spec['pw'], identity_bytes(spec['identity']))
    np.testing.assert_array_equal(fx.z, a['z'])
    np.testing.assert_array_equal(fx.y, a['y'])
    return fx


def layer_tiles(root):
    """All 25x5x64 outputs of the first KWS DW-PW pair as 1x2xCO16 tiles.

    The grid is 5 wide, so columns 3 and 4 share a tile that overlaps column 3.
    SAME padding is materialised by the host with the DW input zero point.
    """
    q = json.loads((root / '10_Experiments/g3/descriptors/pair0_quantization.json').read_text())
    dw = json.loads((root / '10_Experiments/g2/reference/microtile.json').read_text())['dw']
    dw = dict(dw, padding='VALID')
    with np.load(root / '10_Experiments/g2/reference/official_sample.npz', allow_pickle=False) as f:
        d = {k[6:]: f[k].copy() for k in f.files if k.startswith('pair0_')}
    x = np.pad(d['x'], ((0, 0), (1, 1), (1, 1), (0, 0)), constant_values=dw['input_zero_point'])
    out = []
    for y in range(25):
        for col in (0, 2, 3):
            for c in range(0, 64, 16):
                a = dict(x=x[:, y:y + 3, col:col + 4].copy(), wd=d['wd'], bd=d['bd'], wp=d['wp'][:, c:c + 16].copy(), bp=d['bp'][c:c + 16].copy())
                pw = dict(q['pw'], multipliers=q['pw']['multipliers'][c:c + 16], shifts=q['pw']['shifts'][c:c + 16])
                name = f'L{y}_{col}_{c}'
                ids = tuple(hashlib.sha256((s + name).encode()).digest() for s in ('model', 'input', 'desc'))
                fx = Fixture(name, a, dw, pw, ids)
                # Golden is the stored TFLite tensor, not only our own kernels.
                np.testing.assert_array_equal(fx.y, d['y'][:, y:y + 1, col:col + 2, c:c + 16])
                fx.place = (y, col, c)
                out.append(fx)
    return out, d['y']


def random_tile(i):
    r = np.random.default_rng(10_000 + i)
    extreme = i % 4 == 0
    pick = (lambda s: r.choice(np.array([-128, 127], dtype=np.int8), s)) if extreme else (lambda s: r.integers(-128, 128, s, dtype=np.int8))
    a = dict(x=pick((1, 3, 4, 64)), wd=pick((3, 3, 64)), wp=pick((64, 16)),
             bd=r.integers(-200000, 200000, 64, dtype=np.int32), bp=r.integers(-200000, 200000, 16, dtype=np.int32))

    def spec(n, lo, hi):
        ms = [quantize_multiplier(10 ** r.uniform(lo, hi)) for _ in range(n)]
        amin, amax = sorted(int(v) for v in r.integers(-128, 128, 2)) if i % 3 == 0 else (-128, 127)
        return dict(input_zero_point=int(r.integers(-128, 128)), output_zero_point=int(r.integers(-128, 128)), activation_min=amin, activation_max=amax,
                    multipliers=[m for m, _ in ms], shifts=[s for _, s in ms], padding='VALID', stride=[1, 1])
    ids = tuple(r.bytes(32) for _ in range(3))
    return Fixture(f'R{i}', a, spec(64, -4, -1.5), spec(16, -4.5, -2), ids)


def check_trace(path, cases, fixtures, base):
    """Replay every acknowledged byte. Returns one row per case; raises on mismatch."""
    rows, st = [], None
    for line in open(path):
        k, *v = line.split()
        if k == 'S':
            assert st is None, 'previous case unfinished'
            c = cases[int(v[0])]
            fx = fixtures[c['dir']]
            mem = bytearray(2 * SLOT + 1)
            if c['init'] != '-':
                mem = bytearray(int(t, 16) for t in (Path(base) / c['init']).read_text().split())
            st = dict(q=deque(), commits=0, writes=0, lat=[], z_pub=True, start=None)
            continue
        where = f"case {c['id']} ({c['dir']}): {line[:60]}"
        if k == 'B':
            assert not st['q'], where
        elif k == 'b':
            now = latest(mem, fx.config)
            # A published output without frontier must be completed at boot.
            if now and now['flags'] == 4 and mem[-1] == 0:
                st['q'].append(('W', 2 * SLOT, 1))
        elif k == 'C':
            assert not st['q'], where
            z, keep, stop = map(int, v)
            now = latest(mem, fx.config)
            if now and now['generation'] == 0xffffffff:
                assert c['expect'], where  # must be refused: no write may follow
                continue
            ops, _ = commit_transactions(mem, fx.config, bool(z), bool(keep), not z and not keep, stop, fx.arrays)
            st['q'].extend(ops)
            st['commits'] += 1
        elif k in 'WU':
            assert st['q'] and st['q'].popleft() == ('W', int(v[0]), int(v[1])), 'unexpected write ' + where
            mem[int(v[0])] = int(v[1])
            st['writes'] += 1
        elif k == 'D':
            assert not st['q'], 'commit done early ' + where
        elif k == 'X':
            st['q'].clear()
            now = latest(mem, fx.config)
            st['z_pub'] &= bool(now and now['flags'] & 5)
        elif k == 'O':
            got = bytes(int(t, 2) for t in v)
            assert got == fx.arrays['output'], 'output mismatch ' + where
        elif k == 'M':
            assert bytes(int(t, 16) for t in v) == bytes(mem), 'NVM image ' + where
        elif k == 'E':
            assert c['expect'], where
            rows.append(dict(id=c['id'], suite=c['suite'], rejected=True))
            st = None
        elif k == 'P':
            assert not st['q'], where
            final = latest(mem, fx.config)
            assert final and final['output'] == fx.arrays['output'] and mem[-1] == 1, 'durable output ' + where
            cyc, losses, acks, dw, pw, blocked = map(int, v)
            bdw, bpw = fx.pixels * 9 * CI, fx.pixels * fx.co * CI
            if c['init'] == '-':
                assert dw >= bdw and pw >= bpw, where
                if losses == 0:
                    assert (dw, pw) == (bdw, bpw), 'MAC count ' + where
                if st['z_pub']:
                    assert dw == bdw, 'DW recomputed although Z was durable ' + where
                if c['ps'] and not c['sw']:
                    assert pw <= bpw + losses * c['chunk'] * fx.pixels * fx.co, 'PS redo bound ' + where
            rows.append(dict(id=c['id'], suite=c['suite'], rejected=False, cycles=cyc, losses=losses, acks=acks, writes=st['writes'],
                             commits=st['commits'], dw_macs=dw, pw_macs=pw, blocked=blocked))
            st = None
    assert st is None, 'trace truncated'
    return rows


def initial_images(fx, base):
    """Directed NVM images: (name, bytes, must_fail_closed)."""
    cfg, ar = fx.config, fx.arrays

    def apply(mem, *cmd):
        for _, addr, val in commit_transactions(mem, cfg, *cmd, ar)[0]:
            mem[addr] = val
        return mem
    blank = lambda: bytearray(2 * SLOT + 1)
    two = apply(apply(blank(), True, True, False, 16), True, True, False, 32)
    out = apply(bytearray(two), False, False, True, 64)
    images = [('two_slots', two, False), ('complete', out, False)]
    m = bytearray(out); m[-1] = 0; images.append(('output_no_frontier', m, False))
    m = blank(); m[-1] = 1; images.append(('orphan_frontier', m, True))
    m = bytearray(two); m[-1] = 1; images.append(('frontier_without_output', m, True))
    newest = latest(two, cfg)['slot'] * SLOT
    for name, at in (('marker', 0), ('version', 1), ('metadata', 104), ('identity', 40), ('payload', 124 + 7), ('payload_crc', 117)):
        m = bytearray(two); m[newest + at] ^= 0x10; images.append(('corrupt_' + name, m, False))
    m = bytearray(two); m[5] ^= 1; m[SLOT + 5] ^= 1; images.append(('both_corrupt', m, False))
    # Highest generation: a further commit must be refused, not wrapped.
    import struct, zlib
    m = bytearray(two); struct.pack_into('<I', m, newest + 4, 0xffffffff)
    struct.pack_into('<I', m, newest + 120, zlib.crc32(bytes(m[newest + 1:newest + 120]))); images.append(('generation_wrap', m, True))
    # Fully valid records (both CRCs correct) that belong to something else.
    for i, name in enumerate(('model', 'input', 'descriptor')):
        ids = list(cfg['identity']); ids[i] = ids[i][:-2] + f'{int(ids[i][-2:], 16) ^ 1:02x}'
        other = dict(cfg, identity=ids)
        m = blank()
        for _, addr, val in commit_transactions(m, other, True, True, False, 16, ar)[0]:
            m[addr] = val
        images.append((f'foreign_{name}', m, False))
    for name, m, _ in images:
        (Path(base) / f'init_{name}.hex').write_text(''.join(f'{v:02x}\n' for v in m))
    return images
