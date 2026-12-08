#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Matched native ublk/NBD controls using the same Lisp engine and cache device.
Component timings only; the headline workload remains PostgreSQL on Ceph RBD.
"""
import argparse
import json
import mmap
import os
from pathlib import Path
import subprocess
import time
import uuid
from benchmark import guard,run,wait_for,SOURCE
import importlib.util
_spec=importlib.util.spec_from_file_location('ublk_checks',SOURCE/'scripts/integration/check-ublk.py')
_checks=importlib.util.module_from_spec(_spec);_spec.loader.exec_module(_checks)
line=_checks.line


def trial(root,cache,frontend,index):
    log=(root/f'{index}-{frontend}.log').open('w');connector=None;fd=None;proc=None
    try:
        proc=subprocess.Popen(['sbcl','--noinform','--no-sysinit','--no-userinit','--disable-debugger','--script',str(SOURCE/'tests/ublk-worker.lisp'),str(root/'metadata')+'/',cache,'-1','4096',frontend],cwd=SOURCE,env={**os.environ,'XDG_CACHE_HOME':'/var/cache/ceto-lisp'},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,text=True,bufsize=1)
        ready=line(proc,180);assert ready.startswith('READY '),ready
        if frontend=='nbd':
            connector=subprocess.Popen(['python3',str(SOURCE/'scripts/integration/kernel-nbd.py'),'--run-id',ARGS.run_id,'--socket','/run/ceto/2.sock','--device','/dev/nbd2','--expected-bytes',str(16*1024**2)],stdout=log,stderr=subprocess.STDOUT)
            wait_for(lambda:(Path('/sys/block/nbd2/pid')).exists(),timeout=30)
            device='/dev/nbd2'
        else:
            device=ready.split()[1]
            assert not Path('/run/ceto/2.sock').exists(),'Native ublk must have no socket path'
        fd=os.open(device,os.O_RDWR|os.O_DIRECT)
        with mmap.mmap(-1,65536) as buffer:
            assert os.pwritev(fd,[buffer],0)==65536
        os.fsync(fd)
        rows={}
        with mmap.mmap(-1,4096) as buffer:
            for workload in ('primed-read','overwrite-flush'):
                timings=[]
                for i in range(1000):
                    started=time.perf_counter_ns()
                    if workload=='primed-read':assert os.preadv(fd,[buffer],(i%16)*4096)==4096
                    else:
                        buffer[:4]=i.to_bytes(4,'little')
                        assert os.pwritev(fd,[buffer],0)==4096
                        os.fsync(fd)
                    timings.append(time.perf_counter_ns()-started)
                timings.sort();rows[workload]=dict(operations=len(timings),ops_per_second=1e9*len(timings)/sum(timings),p50_us=timings[499]/1000,p95_us=timings[949]/1000,p99_us=timings[989]/1000)
        os.close(fd);fd=None
        if connector:
            run(['nbd-client','-d',device]);assert connector.wait(timeout=10)==0;connector=None
        proc.stdin.write('stop\n');proc.stdin.flush();assert proc.wait(timeout=30)==0
        return dict(frontend=frontend,round=index,results=rows)
    finally:
        if fd is not None:os.close(fd)
        if connector and connector.poll() is None:
            subprocess.run(['nbd-client','-d','/dev/nbd2'],timeout=10);connector.wait(timeout=10)
        if proc and proc.poll() is None:proc.kill();proc.wait()
        log.close()


def main():
    guard(ARGS.run_id)
    run(['modprobe','ublk_drv']);run(['modprobe','nbd','nbds_max=3','max_part=0']);run(['modprobe','loop'])
    root=Path('/state/transport')/uuid.uuid4().hex;root.mkdir(parents=True)
    (root/'metadata').mkdir(mode=0o700)
    raw=root/'cache.raw'
    with raw.open('wb') as stream:stream.truncate(16*1024**2)
    cache=run(['losetup','--sector-size','4096','--find','--show',str(raw)])
    assert (Path('/sys/block')/Path(cache).name/'loop/backing_file').read_text().strip()==str(raw)
    report=dict(passed=False,run_id=ARGS.run_id,trials=[],source=str(SOURCE),conditions='Single client, O_DIRECT, same cache/engine, no uploads; NBD/ublk/ublk/NBD order')
    print('TRANSPORT RESULTS '+str(root),flush=True)
    try:
        for index,frontend in enumerate(('nbd','ublk','ublk','nbd')):
            row=trial(root,cache,frontend,index);report['trials'].append(row)
            print('TRANSPORT '+json.dumps(row),flush=True)
        report['passed']=True
    finally:
        run(['losetup','--detach',cache]);(root/'report.json').write_text(json.dumps(report,indent=2)+'\n')
        print('TRANSPORT RESULTS '+str(root),flush=True)

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--run-id',required=True);ARGS=parser.parse_args();main()
