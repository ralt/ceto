#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Resume a retained private VM for bounded SQL/read/flush diagnostics."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import time
import uuid
import vm

p=argparse.ArgumentParser()
p.add_argument('fixture',type=Path)
p.add_argument('--transactions',type=int,default=200)
p.add_argument('--write-transactions',type=int,default=1000)
p.add_argument('--component-only',action='store_true',help='Measure only local file/cache persistence, leaving the clusters stopped')
a=p.parse_args()
assert 20<=a.transactions<=200 and 200<=a.write_transactions<=2000
fixture=a.fixture.resolve()
old=json.loads((fixture/'reports/report.json').read_text())
assert old['passed'] and len(old['cases'])==4 and old['frontend']=='ublk'
assert old.get('storage-format')==2, 'Use a fresh direct-block-cache fixture; no legacy format support'
assert all(any(c['mode']==mode and c['scale']==10 for c in old['cases']) for mode in ('direct','ceto'))
identifier=uuid.uuid4().hex
directory=fixture/'share/.diagnostics'/identifier
source=directory/'.source'
vm.snapshot_source(source,fixture/'share/.source/.qlot')
manifest=json.loads((fixture/'vm.json').read_text())
assert manifest['run-id']==old['run-id'] and old['machine-id']
hashes={str(f.relative_to(source)):hashlib.sha256(f.read_bytes()).hexdigest() for f in source.rglob('*') if f.is_file() and '.qlot' not in f.parts}
(directory/'sources.json').write_text(json.dumps(dict(head=vm.output(['git','rev-parse','HEAD']),hashes=hashes),indent=2)+'\n')
guest_source='/share/.diagnostics/'+identifier+'/.source'
command='CETO_LAB_SOURCE='+guest_source+' python3 '+guest_source+'/scripts/integration/diagnose.py'
command+=' --run-id '+old['run-id']+' --attempt '+old['attempt']+' --diagnostic '+identifier+' --transactions '+str(a.transactions)+' --write-transactions '+str(a.write_transactions)
if a.component_only:command+=' --component-only'
print('Diagnostic snapshot: '+str(directory),flush=True)
vm.resume(fixture)
with (directory/'host-vmstat.log').open('w') as stream:
    host_monitor=subprocess.Popen(['vmstat','-w','-t','1'],stdout=stream,stderr=subprocess.STDOUT)
try:
    with (directory/'run.log').open('w') as log:
        child=subprocess.Popen(vm.ssh_command(manifest,[command]),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
        for line in child.stdout:
            print(line,end='',flush=True);log.write(line);log.flush()
        code=child.wait()
    archive_path=directory/'reports.tar.gz'
    with archive_path.open('wb') as stream:
        copied=subprocess.run(vm.ssh_command(manifest,['cat /state/results/'+identifier+'-reports.tar.gz']),stdout=stream)
    if copied.returncode==0:
        reports=directory/'reports';reports.mkdir()
        with tarfile.open(archive_path) as archive:archive.extractall(reports,filter='data')
        report=json.loads((reports/'report.json').read_text())
        assert report['passed'] and code==0, 'Diagnostics failed; logs and original private VM retained'
        print('Diagnostic report: '+str(reports/'report.json'),flush=True)
    else:
        raise RuntimeError('No diagnostic archive; inspect retained guest and run.log')
finally:
    host_monitor.terminate();host_monitor.wait(timeout=10)
    try:
        subprocess.run(vm.ssh_command(manifest,["grep -q 'ceto.e2e="+old['run-id']+"' /proc/cmdline && systemctl poweroff"]),timeout=10,
                       stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:pass
    time.sleep(2)
    vm.terminate(manifest)
