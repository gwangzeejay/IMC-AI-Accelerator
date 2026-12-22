"""Verify the integrated DW-PW tile RTL (G10) with Icarus and a Python oracle.

  py -3.12 10_Experiments/verify_g10_tile.py --run-id my-run [--jobs 8] [--quick]

--mutants plants known bugs instead and requires every one to be detected.
Runs are immutable: choose a new --run-id. No energy or silicon claim is made.
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / '09_Simulation'), str(ROOT / '09_Simulation/g10')]
from g4_tools import prepare, execute
import tile_check as tc

RTL = [ROOT / '04_RTL/g10' / n for n in ('recap_ram.sv', 'recap_requantize_pipe.sv', 'recap_checkpoint_ctrl_ram.sv', 'recap_tile_dwpw.sv')] + [ROOT / '04_RTL/g4/recap_int8_mac.sv']
BENCH = [ROOT / '09_Simulation/g10' / n for n in ('tb_tile.sv', 'tb_requant.sv', 'tile_check.py')]
FIELDS = ('dir', 'id', 'z', 'ps', 'chunk', 'cut1', 'cut2', 'mode', 'persist', 'seed', 'stall', 'sw', 'expect', 'backdoor', 'init')


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


class Cases:
    def __init__(self):
        self.all = {}

    def add(self, suite, dir='model', z=0, ps=0, chunk=64, cut1=-1, cut2=-1, mode=0, persist=0, stall=0, sw=0, expect=0, backdoor=1, init='-'):
        i = len(self.all)
        self.all[i] = dict(suite=suite, dir=dir, id=i, z=z, ps=ps, chunk=chunk, cut1=cut1, cut2=cut2, mode=mode, persist=persist,
                           seed=1000 + i, stall=stall, sw=sw, expect=expect, backdoor=backdoor, init=init)


def simulate(tools, vvp, base, cases, fixtures, jobs):
    """Independent shards in parallel; each trace is checked as soon as it ends."""
    items = list(cases.values())
    shards = [items[i::jobs * 4] for i in range(jobs * 4)]

    def one(arg):
        n, shard = arg
        if not shard:
            return []
        f, t = base / f'cases{n}.txt', base / f'trace{n}.txt'
        f.write_text(''.join(' '.join(str(c[k]) for k in FIELDS) + '\n' for c in shard))
        out = execute(base, tools, [tools['vvp'], '-M', tools['ivl'], vvp, '+BASE=' + base.as_posix() + '/', '+CASES=' + f.as_posix(), '+TRACE=' + t.as_posix()], timeout=1500)
        if 'PASS tile testbench' not in out:
            raise AssertionError(out[-1000:])
        rows = tc.check_trace(t, cases, fixtures, base)
        if len(rows) != len(shard):
            raise AssertionError('missing cases')
        t.unlink()
        return rows
    with ThreadPoolExecutor(jobs) as ex:
        futures = [ex.submit(one, a) for a in enumerate(shards)]
        try:
            return [r for f in as_completed(futures) for r in f.result()]
        except BaseException:
            ex.shutdown(wait=False, cancel_futures=True)  # stop at the first failure
            raise


def build_cases(probe, fixtures, layer, randoms, images, quick):
    """probe: fault-free rows keyed by (z,ps,chunk) used only to size cut ranges."""
    c, rng = Cases(), random.Random(20261222)
    for z in (0, 1):
        for ps in (0, 1):
            for chunk in (1, 16, 24, 64):
                for stall in (0, 1):
                    c.add('policy_matrix', z=z, ps=ps, chunk=chunk, stall=stall, backdoor=0)
    for name, _, bad in images:
        for ps in (0, 1):
            c.add('directed_nvm', z=1, ps=ps, chunk=16, expect=int(bad), init=f'init_{name}.hex')
    c.add('directed_config', chunk=0, expect=1)
    c.add('directed_config', chunk=65, expect=1)
    rich = probe[1, 1, 16]
    step = 23 if quick else 1
    for ack in range(1025, rich['acks'], step):          # every NVM write of the busiest policy
        # A cut just after ACK leaves the same NVM as persist=1, so it is not repeated.
        for persist in (0, 1):
            c.add('every_write_cut', z=1, ps=1, chunk=16, cut1=ack, mode=1, persist=persist)
    n = 20 if quick else 120
    for (z, ps, chunk), p in probe.items():
        for _ in range(n):                               # cuts inside computation too
            c.add('cycle_cut', z=z, ps=ps, chunk=chunk, mode=2, cut1=rng.randrange(1, p['cycles']), stall=0)
        for _ in range(n):
            c.add('double_cut', z=z, ps=ps, chunk=chunk, mode=2, cut1=rng.randrange(1, p['cycles']),
                  cut2=p['cycles'] + rng.randrange(1, p['cycles']), stall=rng.randrange(2), sw=rng.randrange(2))
    for f in randoms:
        c.add('random_tensors', dir=f.name, z=1, ps=1, chunk=rng.choice([7, 16, 32]), backdoor=0)
        c.add('random_tensors', dir=f.name, z=rng.randrange(2), ps=1, chunk=16, mode=2, cut1=rng.randrange(1, rich['cycles']), stall=1)
    for f in layer:
        c.add('full_layer', dir=f.name)
        c.add('full_layer_one_loss', dir=f.name, z=1, ps=1, chunk=16, mode=2, cut1=rng.randrange(1, rich['cycles']))
    return c.all


MUTANTS = {  # name: (file, original, broken)
    'marker_before_payload': ('recap_checkpoint_ctrl_ram.sv', 'mem_addr=slot_base(target_slot);end\n            W_DATA', 'mem_addr=slot_base(target_slot);mem_wdata=8\'ha5;end\n            W_DATA'),
    'overwrite_active_slot': ('recap_checkpoint_ctrl_ram.sv', 'active_valid?!active_slot:', 'active_valid?active_slot:'),
    'oldest_generation_wins': ('recap_checkpoint_ctrl_ram.sv', 'gen_of[1]>gen_of[0]', 'gen_of[1]<gen_of[0]'),
    'payload_crc_ignored': ('recap_checkpoint_ctrl_ram.sv', 'if(~crc==payload_crc) begin', 'if(1) begin'),
    'header_crc_ignored': ('recap_checkpoint_ctrl_ram.sv', '123:byte_ok=next_field==~crc;', '123:byte_ok=1;'),
    'identity_ignored': ('recap_checkpoint_ctrl_ram.sv', 'byte_ok=scan_data==id_data;', 'byte_ok=1;'),
    'bank_never_flips': ('recap_checkpoint_ctrl_ram.sv', 'committed_offset<=next_offset;bank<=~bank;', 'committed_offset<=next_offset;'),
    'boot_skips_frontier': ('recap_checkpoint_ctrl_ram.sv', 'if(active_flags[2] && !frontier) state<=FRONTIER;', 'if(0) state<=FRONTIER;'),
    'resume_one_chunk_late': ('recap_tile_dwpw.sv', "ck_flags[1]?ck_offset:16'd0;", "ck_flags[1]?ck_offset+chunk:16'd0;"),
    'restored_ps_dropped': ('recap_tile_dwpw.sv', 'prefix==0?bp_q:sum_q', '1?bp_q:sum_q'),
    'durable_z_recomputed': ('recap_tile_dwpw.sv', 'z_durable<=ck_flags[0];pw_phase<=ck_flags[0];', 'z_durable<=ck_flags[0];pw_phase<=0;'),
    'rounding_nudge_missing': ('recap_requantize_pipe.sv', "64'sd1073741824);", "64'sd0);"),
}


def mutants(args):
    """Each planted bug must make the same bench and oracle fail."""
    out = ROOT / '10_Experiments/g10' / args.run_id
    if out.exists():
        raise FileExistsError('choose a new --run-id')
    tools, model = prepare(ROOT), tc.model_tile(ROOT)

    def one(item):
        name, change = item
        base = Path(tempfile.mkdtemp(prefix='recap_g10m_'))
        try:
            model.write(base)
            images = tc.initial_images(model, base)
            (base / 'params.vh').write_text('localparam integer IH=3,IW=4,CI=64,CO=16,ZB=128,PB=128,OB=32,SLOT=512;\n')
            for p in RTL + BENCH[:2] + [ROOT / '04_RTL/g4/recap_requantize.sv']:
                shutil.copy2(p, base)
            if change:
                f, a, b = change
                text = (base / f).read_text()
                if text.count(a) != 1:
                    raise RuntimeError('mutation no longer applies: ' + name)
                (base / f).write_text(text.replace(a, b))
            execute(base, tools, [tools['iverilog'], '-B' + str(tools['ivl']), '-g2012', '-I', '.', '-s', 'tb_tile', '-o', 'tile.vvp', *[p.name for p in RTL], 'tb_tile.sv'])
            c = Cases()
            for img, _, bad in images:
                c.add('directed', z=1, ps=1, chunk=16, expect=int(bad), init=f'init_{img}.hex')
            for cut in (4000, 6500, 9000, 11000, 12500, 13500):
                c.add('cut', z=1, ps=1, chunk=16, mode=2, cut1=cut)
            try:
                execute(base, tools, [tools['iverilog'], '-B' + str(tools['ivl']), '-g2012', '-s', 'tb_requant', '-o', 'rq.vvp', 'recap_requantize_pipe.sv', 'recap_requantize.sv', 'tb_requant.sv'])
                execute(base, tools, [tools['vvp'], '-M', tools['ivl'], 'rq.vvp', '+SEED=9', '+N=20000'])
                simulate(tools, 'tile.vvp', base, c.all, {'model': model}, 1)
                return name, None
            except (AssertionError, RuntimeError) as e:
                return name, (str(e).strip().splitlines() or ['checker assertion'])[-1 if isinstance(e, AssertionError) else 1][:160]
        finally:
            shutil.rmtree(base, ignore_errors=True)
    with ThreadPoolExecutor(args.jobs) as ex:
        found = dict(ex.map(one, [('unmodified', None), *MUTANTS.items()]))
    for k, v in found.items():
        print(f'{k:26s} {v or "PASSES"}')
    if found.pop('unmodified') is not None:
        raise AssertionError('unmodified RTL failed the mutation cases')
    missed = [k for k, v in found.items() if v is None]
    out.mkdir(parents=True)
    (out / 'mutants.json').write_text(json.dumps(dict(status='FAIL' if missed else 'PASS_ALL_MUTANTS_DETECTED', detected=found, missed=missed,
                                                      source_sha256={p.relative_to(ROOT).as_posix(): sha(p) for p in RTL + BENCH}), indent=2) + '\n')
    if missed:
        raise AssertionError('undetected: ' + ', '.join(missed))


def run(args):
    out = ROOT / '10_Experiments/g10' / args.run_id
    if out.exists():
        raise FileExistsError('choose a new --run-id')
    start = time.perf_counter()
    stamp = lambda what: print(f'[{time.perf_counter() - start:6.1f} s] {what}', flush=True)
    before = {p: sha(p) for p in RTL + BENCH + [Path(__file__)]}
    tools = prepare(ROOT)
    base = Path(tempfile.mkdtemp(prefix='recap_g10_'))
    try:
        model = tc.model_tile(ROOT)
        layer, golden = tc.layer_tiles(ROOT)
        if args.quick:
            layer = layer[::15]
        randoms = [tc.random_tile(i) for i in range(4 if args.quick else 48)]
        fixtures = {f.name: f for f in [model, *layer, *randoms]}
        for f in fixtures.values():
            f.write(base)
        images = tc.initial_images(model, base)
        stamp('fixtures written')
        (base / 'params.vh').write_text('localparam integer IH=3,IW=4,CI=64,CO=16,ZB=128,PB=128,OB=32,SLOT=512;\n')
        for p in RTL + BENCH[:2] + [ROOT / '04_RTL/g4/recap_requantize.sv']:
            shutil.copy2(p, base)
        ivl = [tools['iverilog'], '-B' + str(tools['ivl']), '-g2012', '-Wall']
        log = execute(base, tools, ivl + ['-I', '.', '-s', 'tb_tile', '-o', 'tile.vvp', *[p.name for p in RTL], 'tb_tile.sv'])
        log += execute(base, tools, ivl + ['-s', 'tb_requant', '-o', 'requant.vvp', 'recap_requantize_pipe.sv', 'recap_requantize.sv', 'tb_requant.sv'])

        stamp('compiled')

        def requant(seed):
            text = execute(base, tools, [tools['vvp'], '-M', tools['ivl'], 'requant.vvp', f'+SEED={seed}', f'+N={20000 if args.quick else 500000}'], timeout=600)
            return tuple(map(int, re.search(r'PASS requant compared=(\d+) error_cases=(\d+)', text).groups()))
        with ThreadPoolExecutor(4) as ex:
            rq = list(ex.map(requant, range(1, 5)))
        stamp(f'requant {sum(r[0] for r in rq)} compared')

        pc = Cases()
        keys = [(0, 0, 16), (0, 1, 16), (1, 0, 16), (1, 1, 16), (0, 0, 64), (1, 0, 64)]
        for z, ps, chunk in keys:
            pc.add('probe', z=z, ps=ps, chunk=chunk)
        probe = dict(zip(keys, sorted(simulate(tools, 'tile.vvp', base, pc.all, fixtures, args.jobs), key=lambda r: r['id'])))
        stamp('probe done')
        cases = build_cases(probe, fixtures, layer, randoms, images, args.quick)
        rows = simulate(tools, 'tile.vvp', base, cases, fixtures, args.jobs)
        stamp(f'{len(rows)} cases simulated and checked')
    finally:
        shutil.rmtree(base, ignore_errors=True)
    if {p: sha(p) for p in before} != before:
        raise RuntimeError('sources changed during the run')
    suites = defaultdict(Counter)
    for r in rows:
        s = suites[r['suite']]
        s['cases'] += 1
        s['rejected_as_expected'] += r['rejected']
        for k in ('losses', 'writes', 'commits', 'cycles'):
            s[k] += r.get(k, 0)
    coverage = np.zeros(golden.shape[1:], int)
    for f in layer:
        y, x, ch = f.place
        coverage[y, x:x + 2, ch:ch + 16] += 1
    report = dict(status='PASS_G10_TILE_RTL', quick=args.quick, cases=len(rows), suites={k: dict(v) for k, v in suites.items()},
                  executed_losses=sum(r.get('losses', 0) for r in rows), checked_nvm_writes=sum(r.get('writes', 0) for r in rows),
                  requant=dict(compared=sum(r[0] for r in rq), error_cases=sum(r[1] for r in rq)),
                  full_layer=dict(tiles=len(layer), outputs=int(golden.size), outputs_covered=int((coverage > 0).sum())),
                  fault_free={f'z{z}ps{p}_ci{c}': {k: v for k, v in r.items() if k not in ('id', 'suite', 'rejected')} for (z, p, c), r in probe.items()},
                  scope='One 1x2xCO16 CI64 tile, scalar MAC, byte NVM model with atomic marker and persistence ACK. Finite tests, not a formal proof; no CIM macro, energy or silicon result.',
                  elapsed_s=round(time.perf_counter() - start, 1), source_sha256={p.relative_to(ROOT).as_posix(): h for p, h in before.items()},
                  tool_sha256={n: sha(tools[n]) for n in ('iverilog', 'vvp')})
    out.mkdir(parents=True)
    (out / 'compile.log').write_text(log, encoding='utf-8')
    with (out / 'cases.jsonl').open('w') as f:
        for r in sorted(rows, key=lambda r: r['id']):
            f.write(json.dumps(dict(cases[r['id']], **r)) + '\n')
    (out / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps({k: v for k, v in report.items() if 'sha256' not in k}, indent=1))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--run-id', required=True)
    p.add_argument('--jobs', type=int, default=12)
    p.add_argument('--quick', action='store_true', help='small smoke subset; not evidence')
    p.add_argument('--mutants', action='store_true', help='check that planted bugs are detected')
    a = p.parse_args()
    mutants(a) if a.mutants else run(a)
