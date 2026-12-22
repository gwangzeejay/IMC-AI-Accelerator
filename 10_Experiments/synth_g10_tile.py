"""Synthesize, place and route the G10 tile for a Lattice ECP5-25F.

  py -3.12 10_Experiments/synth_g10_tile.py --run-id my-run

Uses the pinned OSS CAD Suite archive already fetched by setup_g4_tools.py.
Pins are auto-placed and I/O is unconstrained: this is an out-of-context fit
and register-to-register timing estimate, not a board build or a measurement.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '09_Simulation'))
from g4_tools import prepare, execute

RTL = sorted((ROOT / '04_RTL/g10').glob('*.sv')) + [ROOT / '04_RTL/g4/recap_int8_mac.sv']
PNR = ROOT / 'tmp/g10_tools/oss-cad-suite'
TARGET = dict(device='LFE5U-25F', package='CABGA381', speed_grade=6, target_mhz=50)


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def pnr_tool():
    """nextpnr-ecp5 plus its Python library, from the archive on disk."""
    if not (PNR / 'bin/nextpnr-ecp5.exe').exists() or not (PNR / 'lib/python3.11/encodings').is_dir():
        with tarfile.open(ROOT / 'tmp/g4_tools/oss-cad-suite-windows-x64-20261014.tgz') as tar:
            for m in tar:
                n = m.name
                if n.endswith('bin/nextpnr-ecp5.exe') or ('/lib/python3.11/' in n and '/site-packages/' not in n and '/test/' not in n):
                    tar.extract(m, PNR.parent, filter='data')
    return PNR / 'bin/nextpnr-ecp5.exe'


def run(args):
    out = ROOT / '10_Experiments/g10' / args.run_id
    if out.exists():
        raise FileExistsError('choose a new --run-id')
    tools, source = prepare(ROOT), pnr_tool()
    base = Path(tempfile.mkdtemp(prefix='recap_g10s_'))
    try:
        for p in RTL:
            shutil.copy2(p, base)
        shutil.copy2(source, base / 'nextpnr-ecp5.exe')
        log = execute(base, tools, [tools['yosys'], '-p', 'read_verilog -sv ' + ' '.join(p.name for p in RTL) +
                      '; synth_ecp5 -top recap_tile_dwpw -json tile.json; check -assert; tee -o stat.json stat -json'], timeout=300)
        env = dict(tools['env'], PYTHONHOME=str(PNR))

        def route(seed):
            r = subprocess.run([str(base / 'nextpnr-ecp5.exe'), '--25k', '--package', TARGET['package'], '--speed', str(TARGET['speed_grade']), '--json', 'tile.json',
                                '--lpf-allow-unconstrained', '--freq', str(TARGET['target_mhz']), '--seed', str(seed), '--report', f'r{seed}.json'],
                               cwd=base, env=env, capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=400)
            text = r.stdout + r.stderr
            if r.returncode:
                raise RuntimeError(text[-2000:])
            rep = json.loads((base / f'r{seed}.json').read_text())
            return seed, rep, text
        with ThreadPoolExecutor(3) as ex:
            routed = list(ex.map(route, (1, 2, 3)))
        cells = json.loads((base / 'stat.json').read_text())['modules']['\\recap_tile_dwpw']['num_cells_by_type']
        fmax = {s: round(next(iter(r['fmax'].values()))['achieved'], 2) for s, r, _ in routed}
        used = {k: v for k, v in routed[0][1]['utilization'].items() if v['used']}
        report = dict(status='PASS_ECP5_PLACE_AND_ROUTE' if min(fmax.values()) >= TARGET['target_mhz'] else 'TIMING_NOT_MET', target=TARGET, fmax_mhz_by_seed=fmax,
                      yosys_cells=cells, utilization=used, area_mm2=None, power_w=None, board_tested=False,
                      scope='Full-size 1x2xCO16 CI64 tile, SLOT 512; auto-placed pins, no I/O timing. Tool estimate only.',
                      source_sha256={p.relative_to(ROOT).as_posix(): sha(p) for p in RTL}, tool_sha256=dict(yosys=sha(tools['yosys']), nextpnr_ecp5=sha(source)))
        out.mkdir(parents=True)
        (out / 'yosys.log').write_text(log, encoding='utf-8')
        for s, _, text in routed:
            (out / f'nextpnr_seed{s}.log').write_text(text, encoding='utf-8')
        (out / 'fpga.json').write_text(json.dumps(report, indent=2) + '\n')
        print(json.dumps({k: v for k, v in report.items() if 'sha256' not in k}, indent=1))
    finally:
        shutil.rmtree(base, ignore_errors=True)


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--run-id', required=True)
    run(p.parse_args())
