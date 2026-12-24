#!/usr/bin/env python3
"""Build a preparation report from configuration/optional inventory JSON only."""
import argparse
import json
import os
from pathlib import Path
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'worker'))
from enrichment_toolchain import prepare_plan,check_tools

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--settings',type=Path,required=True)
    p.add_argument('--inventory',type=Path,help='Previously prepared text inventory; never scan sources')
    p.add_argument('--node',choices=['mac','worker'],default='mac')
    p.add_argument('--check-tools',action='store_true',help='Check local PATH/package metadata only; no probes/weights/network')
    p.add_argument('--output',type=Path,required=True,help='New private local JSON; never overwrites a file')
    a=p.parse_args();settings=json.loads(a.settings.read_text())
    plan=prepare_plan(settings,json.loads(a.inventory.read_text()) if a.inventory else None,a.node)
    if a.check_tools:plan['localToolAvailability']=check_tools(settings)
    # No original paths or credentials are printed. User explicitly chooses report output.
    a.output.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
    fd=os.open(a.output,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
    with os.fdopen(fd,'w') as f:json.dump(plan,f,ensure_ascii=False,indent=2,allow_nan=False)
    print('Preparation saved; no media scanned, no model loaded, no jobs dispatched.')
if __name__=='__main__':main()
