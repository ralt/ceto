#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
import argparse
import uuid
import json
from pathlib import Path
import subprocess
import time
import re
import tarfile
import vm

parser=argparse.ArgumentParser();parser.add_argument('--fixture',type=Path);parser.add_argument('--transport',action='store_true');args=parser.parse_args()
identifier=uuid.uuid4().hex
if args.fixture:
    directory=args.fixture.resolve()
    snapshot=directory/'share/.ublk-check'/identifier
    vm.snapshot_source(snapshot,directory/'share/.source/.qlot')
    source='/share/.ublk-check/'+identifier
    vm.resume(directory)
else:
    directory=vm.boot();source='/share/.source'
manifest=json.loads((directory/'vm.json').read_text())
log=directory/('ublk-check-'+identifier+'.log')
try:
    suites=['check-ublk.py']+(['transport-benchmark.py'] if args.transport else [])
    with log.open('w') as stream:
        for suite in suites:
            child=subprocess.Popen(vm.ssh_command(manifest,['CETO_LAB_SOURCE='+source+' python3 '+source+'/scripts/integration/'+suite+' --run-id '+manifest['run-id']]),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1)
            for line in child.stdout:
                print(line,end='',flush=True);stream.write(line);stream.flush()
            code=child.wait()
            if code:break
    output=log.read_text()
    for kind,root in set(re.findall(r'(UBLK|TRANSPORT) RESULTS (/state/(?:ublk-check|transport)/[a-f0-9]{32})',output)):
        destination=directory/(kind.lower()+'-reports-'+identifier)
        destination.mkdir()
        archive_path=destination/'evidence.tar.gz'
        with archive_path.open('wb') as stream:
            copied=subprocess.run(vm.ssh_command(manifest,['tar --exclude=cache.raw -czf - -C '+root+' .']),stdout=stream)
        if copied.returncode==0:
            with tarfile.open(archive_path) as archive:archive.extractall(destination,filter='data')
            print('Evidence: '+str(destination),flush=True)
    assert code==0,'Kernel tests failed; guest fixture retained'

finally:
    try:subprocess.run(vm.ssh_command(manifest,["grep -q 'ceto.e2e="+manifest['run-id']+"' /proc/cmdline && systemctl poweroff"]),timeout=10,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:pass
    time.sleep(2);vm.terminate(manifest)
    print('VM fixture retained: '+str(directory),flush=True)
