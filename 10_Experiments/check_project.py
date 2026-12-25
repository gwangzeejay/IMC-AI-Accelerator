"""One read-only integrity command for original G2-G6 and current G8 evidence.

A checkout of the public repository lacks some hashed files on purpose (COCO
images, compiled simulations, local tool data). They are listed in the report
and the status becomes PASS_PUBLISHED_FILES_ONLY. Use --strict to reject that.
"""
import argparse
import json
from pathlib import Path
from audit_g8 import audit,sha,verify

ROOT=Path(__file__).resolve().parents[1]

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--legacy-only',action='store_true')
    parser.add_argument('--run-id',default='20261023-v2')
    parser.add_argument('--rtl-run-id',default='rtl-20261023-v3')
    parser.add_argument('--strict',action='store_true',help='fail if any hashed file is absent')
    args=parser.parse_args();count=0;absent=None if args.strict else set()
    for g in range(2,7):
        m=json.loads((ROOT/f'10_Experiments/manifests/g{g}_run.json').read_text())
        for name,digest in m['sha256'].items():
            count+=verify(name,digest,absent,'Legacy mismatch: ')
    report=dict(status='PASS_PROJECT_INTEGRITY',legacy_hash_entries=count,fresh_execution=False,checker_sha256=sha(Path(__file__)))
    if not args.legacy_only:
        report['g8']=audit(args.run_id,absent)
        out=ROOT/'10_Experiments/g8'/args.rtl_run_id
        rtl=json.loads((out/'rtl_report.json').read_text())
        for name,digest in rtl['source_sha256'].items():
            verify(name,digest,label='RTL source changed: ')
        for name,digest in rtl['artifact_sha256'].items():
            verify(name,digest,label='RTL artifact changed: ')
        if rtl['status']!='PASS_G8_OUTPUT_LOG_RTL':raise AssertionError('RTL did not pass')
        report['rtl']=dict(status=rtl['status'],reset_cut_cases=rtl['reset_cut_cases'],invalid_commands=rtl['invalid_commands'])
    if absent:
        report['status']='PASS_PUBLISHED_FILES_ONLY'
        report['unpublished_files_not_checked']=dict(count=len(absent),files=sorted(absent))
    print(json.dumps(report,indent=2))

if __name__=='__main__':main()
