#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Real ublk kernel regressions. All devices belong to this guarded guest."""
import argparse
import ctypes
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor
import json
import mmap
import os
from pathlib import Path
import random
import select
import subprocess
import time
import uuid
from benchmark import guard, run, wait_for, SOURCE


def line(proc, timeout=120):
    assert select.select([proc.stdout], [], [], timeout)[0], 'Worker control timeout'
    text=proc.stdout.readline().strip()
    assert text, 'Worker exited; inspect retained stderr'
    return text


def command(proc, text):
    proc.stdin.write(text+'\n');proc.stdin.flush()
    assert line(proc, 10)=='OK'


def direct_write(fd, offset, data):
    with mmap.mmap(-1,len(data)) as buffer:
        buffer[:]=data
        assert os.pwritev(fd,[buffer],offset)==len(data)


def direct_read(fd, offset, length):
    with mmap.mmap(-1,length) as buffer:
        assert os.preadv(fd,[buffer],offset)==length
        return buffer[:]



@contextmanager
def workers(proc):
    pool=ThreadPoolExecutor(max_workers=4)
    try:
        yield pool
    except BaseException:
        tasks=Path('/proc')/str(proc.pid)/'task'
        for task in tasks.glob('*'):
            try:
                print('BLOCKED',task.name,(task/'comm').read_text().strip(),(task/'wchan').read_text(),flush=True)
                print((task/'stack').read_text(),flush=True)
            except OSError:pass
        if proc.poll() is None:proc.kill();proc.wait()
        raise
    finally:
        pool.shutdown(wait=True,cancel_futures=True)


def start_worker(directory,device,sector,stderr):
    proc=subprocess.Popen(['sbcl','--noinform','--no-sysinit','--no-userinit','--disable-debugger','--script',str(SOURCE/'tests/ublk-worker.lisp'),str(directory)+'/',device,'-1',str(sector)],cwd=SOURCE,env={**os.environ,'XDG_CACHE_HOME':'/var/cache/ceto-lisp'},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=stderr,text=True,bufsize=1)
    ready=line(proc,180);assert ready.startswith('READY /dev/ublkb'),ready
    proc.cookie=int(ready.split()[2])
    return proc,ready.split()[1]


def reap_dead(block,pid,cookie):
    lib=ctypes.CDLL(str(SOURCE/'artifacts/.native/libceto-ublk.so'))
    lib.ceto_ublk_delete_dead.argtypes=[ctypes.c_int,ctypes.c_int,ctypes.c_uint64]
    lib.ceto_ublk_delete_dead.restype=ctypes.c_int
    number=int(Path(block).name.removeprefix('ublkb'))
    wrong=(cookie % 281474976710655)+1
    assert lib.ceto_ublk_delete_dead(number,pid,wrong) < 0, 'Wrong export token accepted'
    # Ring/file release and the driver's stop work can outlive waitpid.
    # Retry only refusal: every attempt still checks state, PID death and token.
    def cleanup():
        result=lib.ceto_ublk_delete_dead(number,pid,cookie)
        if result==0:return True
        if result==-16:return False
        raise RuntimeError(('delete exact dead test device',number,pid,result))
    wait_for(cleanup,timeout=10)
    wait_for(lambda:not Path('/dev/ublkc'+str(number)).exists(),timeout=10)


def main(run_id):
    guard(run_id)
    run(['modprobe','ublk_drv']);run(['modprobe','loop'])
    root=Path('/state/ublk-check')/uuid.uuid4().hex;root.mkdir(parents=True)
    report=dict(passed=False,run_id=run_id,cases=[],root=str(root))
    print('UBLK RESULTS '+str(root),flush=True)
    try:
        for sector in (4096,512):
            directory=root/str(sector);directory.mkdir(mode=0o700)
            raw=directory/'cache.raw'
            with raw.open('wb') as stream:stream.truncate(16*1024**2)
            device=run(['losetup','--sector-size','4096','--find','--show',str(raw)])
            assert (Path('/sys/block')/Path(device).name/'loop/backing_file').read_text().strip()==str(raw)
            stderr=(directory/'worker.log').open('w');proc=None;fd=None
            try:
                proc,block=start_worker(directory,device,sector,stderr)
                assert Path(block).is_block_device()
                queue=Path('/sys/block')/Path(block).name/'queue'
                assert int((queue/'logical_block_size').read_text())==sector
                assert (queue/'write_cache').read_text().strip()=='write back'
                fd=os.open(block,os.O_RDWR|os.O_DIRECT)
                rng=random.Random(42);model=bytearray(512*1024)
                for i in range(600):
                    offset=rng.randrange(len(model)//sector)*sector;data=rng.randbytes(sector)
                    direct_write(fd,offset,data);model[offset:offset+sector]=data
                    if i%7==0:os.fsync(fd)
                    probe=rng.randrange(len(model)//sector)*sector
                    assert direct_read(fd,probe,sector)==model[probe:probe+sector]
                os.fsync(fd)
                assert direct_read(fd,0,len(model))==model
                # Concurrent direct IO and flushes through the actual kernel.
                def region_worker(index):
                    random_source=random.Random(900+index);base=index*131072
                    local=bytearray(model[base:base+131072])
                    for i in range(200):
                        offset=random_source.randrange(len(local)//sector)*sector
                        data=random_source.randbytes(sector)
                        direct_write(fd,base+offset,data);local[offset:offset+sector]=data
                        if i%7==0:os.fsync(fd)
                        assert direct_read(fd,base+offset,sector)==data
                    return base,local
                with workers(proc) as pool:
                    jobs=[pool.submit(region_worker,i) for i in range(4)]
                    for job in jobs:
                        base,local=job.result(timeout=30);model[base:base+len(local)]=local
                os.fsync(fd)
                assert direct_read(fd,0,len(model))==model
                # Independent READ/FLUSH must remain available while an
                # unaccepted write waits for a new dirty slot.
                command(proc,'limits 524288')
                with workers(proc) as pool:
                    blocked=pool.submit(direct_write,fd,8*1024**2,b'B'*sector)
                    time.sleep(.2);assert not blocked.done()
                    assert pool.submit(direct_read,fd,0,sector).result(timeout=5)==model[:sector]
                    # Another bounded writer can overwrite an admitted dirty
                    # range while the new-slot request remains backpressured.
                    pool.submit(direct_write,fd,0,b'P'*sector).result(timeout=5)
                    model[:sector]=b'P'*sector
                    pool.submit(os.fsync,fd).result(timeout=5)
                    command(proc,'limits 1048576');blocked.result(timeout=5)
                    command(proc,'delay')
                    read=pool.submit(direct_read,fd,12*1024**2,sector)
                    command(proc,'entered')
                    pool.submit(direct_write,fd,0,b'C'*sector).result(timeout=5)
                    pool.submit(os.fsync,fd).result(timeout=5)
                    command(proc,'release');assert read.result(timeout=5)==bytes(sector)
                model[:sector]=b'C'*sector
                os.fsync(fd)
                # Stop with an active foreign buffer still held by a slow Lisp
                # read. Kernel cancellation must not deallocate it prematurely.
                command(proc,'delay')
                with workers(proc) as pool:
                    pending=pool.submit(direct_read,fd,13*1024**2,sector)
                    command(proc,'entered');command(proc,'begin-stop')
                    command(proc,'release');command(proc,'join-stop')
                    try:pending.result(timeout=5)
                    except OSError:pass
                os.close(fd);fd=None
                proc.stdin.write('stop\n');proc.stdin.flush();assert proc.wait(timeout=30)==0
                assert not Path(block).exists()
                proc,block=start_worker(directory,device,sector,stderr)
                fd=os.open(block,os.O_RDWR|os.O_DIRECT)
                assert direct_read(fd,0,len(model))==model
                os.fsync(fd)
                pid=proc.pid;proc.kill();proc.wait(timeout=10)
                try:
                    direct_read(fd,0,sector)
                    raise AssertionError('Dead service silently served disk data')
                except OSError:pass
                os.close(fd);fd=None
                reap_dead(block,pid,proc.cookie)
                proc,block=start_worker(directory,device,sector,stderr)
                fd=os.open(block,os.O_RDWR|os.O_DIRECT)
                assert direct_read(fd,0,len(model))==model
                assert direct_read(fd,8*1024**2,sector)==b'B'*sector
                # Interrupt an unacknowledged write after its map reaches the
                # device. Previously flushed model bytes must survive again.
                command(proc,'arm local-map-written')
                with workers(proc) as pool:
                    def write_and_flush():
                        direct_write(fd,9*1024**2,b'D'*sector);os.fsync(fd)
                    interrupted=pool.submit(write_and_flush)
                    assert line(proc,10)=='BOUNDARY'
                    pid=proc.pid;proc.kill();proc.wait(timeout=10)
                    try:interrupted.result(timeout=10)
                    except OSError:pass
                os.close(fd);fd=None;reap_dead(block,pid,proc.cookie)
                proc,block=start_worker(directory,device,sector,stderr)
                fd=os.open(block,os.O_RDWR|os.O_DIRECT)
                assert direct_read(fd,0,len(model))==model
                assert direct_read(fd,9*1024**2,sector) in (bytes(sector),b'D'*sector)
                os.close(fd);fd=None
                proc.stdin.write('stop\n');proc.stdin.flush();assert proc.wait(timeout=30)==0
                assert not Path(block).exists()
                # Corrupt required metadata with no server/device attached.
                cache_fd=os.open(device,os.O_RDWR|os.O_DIRECT)
                record=bytearray(direct_read(cache_fd,4096,4096));record[24]^=1
                direct_write(cache_fd,4096,record);os.fsync(cache_fd);os.close(cache_fd)
                failed=subprocess.run(['sbcl','--noinform','--no-sysinit','--no-userinit','--disable-debugger','--script',str(SOURCE/'tests/ublk-worker.lisp'),str(directory)+'/',device,'-1',str(sector)],cwd=SOURCE,env={**os.environ,'XDG_CACHE_HOME':'/var/cache/ceto-lisp'},stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=60)
                (directory/'corruption.log').write_text(failed.stderr)
                assert failed.returncode!=0 and 'READY' not in failed.stdout and 'CORRUPT-STATE' in failed.stderr
                report['cases'].append(dict(sector=sector,seeded_operations=600,concurrent_operations=800,crash_recoveries=2,corrupt_mapping_rejected=True,passed=True,device=block))
                print(f'PASS sector={sector}: model, concurrency, flush, isolation, two crash recoveries, corrupt-map refusal, stop',flush=True)
            finally:
                if fd is not None:os.close(fd)
                if proc and proc.poll() is None:proc.kill();proc.wait()
                stderr.close()
                run(['losetup','--detach',device])
        report['passed']=True
    except BaseException as exc:
        report['failure']=repr(exc);raise
    finally:
        (root/'report.json').write_text(json.dumps(report,indent=2)+'\n')
        print('UBLK RESULTS '+str(root),flush=True)

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--run-id',required=True);a=p.parse_args();main(a.run_id)
