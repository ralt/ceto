#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Guest-only SQL read regression, reusing the guarded Ceph benchmark fixture."""
import argparse
import json
import re
import subprocess
import time
from pathlib import Path
import benchmark as bench
import diagnose

class ReadLab(bench.Lab):
    def __init__(self,*args,force_backend=False,**kwargs):
        super().__init__(*args,**kwargs)
        self.force_backend=force_backend
        self.report['bluestore-cache']='cleared-before-each-hot-batch' if force_backend else 'normal'
        self.report.update(kind='postgresql-read-regression',read_cases=[],background_writers=[],
                           read_transactions=200,background_write_rate=25,
                           workload='4096-account range aggregates; Zipf 1.1; one read client; seed 42')

    def case(self,scale):
        image=('pg-'+self.original_attempt[:12]+'-'+self.mode+'-'+str(scale)) if hasattr(self,'original_attempt') else None
        super().case(scale,image=image)

    def read(self,case,scale,label,count=200,regions=None,require_block_io=True):
        row=diagnose.measure(self,case,self.mode+'-'+label,'account-ranges.sql',scale,count,
                             self.mapped_rbd,regions=regions)
        row.update(mode=self.mode,regions=regions or 100000*scale//4096)
        assert row['pg_io']['blocks_read']>=128, 'Reads did not leave PostgreSQL buffers'
        if require_block_io:assert row['block_io']['reads']>0, 'Reads did not reach kernel RBD'
        if self.service:
            row['ceto_frontend_read_bytes']=sum(b['io']['read-bytes']-a['io']['read-bytes'] for a,b in
                       zip(row['ceto_before']['osds'],row['ceto_after']['osds']))
            if require_block_io and self.force_backend:
                assert row['ceto_frontend_read_bytes']>0, 'Forced backend read bypassed Ceto'
        if self.service:
            row['provider_requests']={k:row['ceto_after']['provider'][k]-row['ceto_before']['provider'][k]
                                      for k in ('gets','puts')}
        return row

    def drop_page_cache(self):
        bench.run(['sync'])
        if self.force_backend:
            for osd in range(3):
                self.docker('exec',self.ceph,'ceph','--admin-daemon',f'/state/osd.{osd}.asok','flush_store_cache')
        Path('/proc/sys/vm/drop_caches').write_text('1\n')

    def record(self,row):
        self.report['read_cases'].append(row);self.save()

    def phase(self,case,scale,phase,clients=1):
        if phase=='cold':
            self.docker('cp',str(bench.SOURCE/'scripts/integration/account-ranges.sql'),self.pg+':/tmp/account-ranges.sql')
            for label in ('range-cold','range-warm'):
                self.record(self.read(case,scale,label,count=200))
            return dict(transactions=0,kind='read-only-history-accounting')
        for i in range(2):
            self.drop_page_cache()
            self.read(case,scale,'prime-'+str(i),regions=8,require_block_io=False)
        self.sql('checkpoint')
        if self.service:
            self.service.drain();assert self.service.command('upload-off')=='OK'
        for i in range(3):
            self.drop_page_cache()
            row=self.read(case,scale,'cached-idle-'+str(i),regions=8)
            if self.service:assert row['provider_requests']==dict(gets=0,puts=0), 'Idle reads missed local cache'
            self.record(row)
        if self.service:assert self.service.command('upload-on')=='OK'
        # A bounded, rate-limited SQL writer supplies genuine OSD uploads. Its
        # transactions are included in the parent harness's integrity accounting.
        log=case/'background-writer.txt'
        command=['docker','exec',self.pg,'pgbench','-U','postgres','-T','60','-R','25',
                 '-c','1','-j','1','-n','-M','prepared','--random-seed=43',
                 '-D','accounts=100000','-D','branches='+str(scale),'-D','tellers='+str(10*scale),
                 '-f','/tmp/tpcb.sql','postgres']
        before=self.snapshot()
        with log.open('w') as stream:
            writer=subprocess.Popen(command,stdout=stream,stderr=subprocess.STDOUT)
            try:
                if self.service:
                    bench.wait_for(lambda:self.snapshot()['provider']['puts']>before['provider']['puts'])
                else:
                    bench.wait_for(lambda:int(self.sql('select count(*) from pgbench_history'))>0)
                active_puts=0
                for i in range(5):
                    assert writer.poll() is None,'Background writer ended before read phase'
                    self.drop_page_cache()
                    row=self.read(case,scale,'cached-active-'+str(i),regions=8)
                    assert writer.poll() is None,'Background writer ended during read phase'
                    if self.service:active_puts+=row['provider_requests']['puts']
                    self.record(row)
                if self.service:assert active_puts>0,'No upload overlapped the read measurements'
            finally:
                # Wait outside timing for its bounded 60-second run to finish.
                code=writer.wait(timeout=120)
        text=log.read_text();assert code==0 and not re.search(r'number of failed transactions:\s*[1-9]',text),text
        transactions=int(re.search(r'number of transactions actually processed:\s*(\d+)',text).group(1))
        self.report['background_writers'].append(dict(mode=self.mode,transactions=transactions,rate=25,seconds=60))
        if self.service:self.service.drain()
        self.save()
        return dict(transactions=transactions,kind='background-writer-history-accounting')

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--run-id',required=True);p.add_argument('--duration',type=int,default=10)
    p.add_argument('--force-backend',action='store_true')
    p.add_argument('--modes',nargs='+',choices=('direct','ceto'),default=['direct','ceto'])
    p.add_argument('--attempt');p.add_argument('--diagnostic')
    a=p.parse_args()
    if a.attempt:
        bench.guard(a.run_id)
        original=Path('/state/results')/a.attempt
        old=json.loads((original/'report.json').read_text())
        assert old['run-id']==a.run_id and old['storage-format']==2 and old['frontend']=='ublk'
        assert old['machine-id']==Path('/etc/machine-id').read_text().strip()
        assert old.get('kind')=='postgresql-read-regression'
        lab=ReadLab(a.run_id,a.duration,[10],1048576,attempt=a.diagnostic,force_backend=a.force_backend)
        lab.original_attempt=a.attempt;lab.report['resumed-from']=a.attempt
        lab.execute(a.modes,restore=lambda mode:diagnose.restore_mode(lab,original,old,mode))
    else:
        ReadLab(a.run_id,a.duration,[10],1048576,force_backend=a.force_backend).execute(a.modes)
