#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Read and flush diagnostics using an original, retained PostgreSQL VM fixture."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import socket
import sys
import tarfile
import time
import uuid
import benchmark as bench

SOURCE = Path(__file__).resolve().parents[2]
bench.SOURCE = SOURCE
sys.path.insert(0, str(SOURCE / 'tests'))
from swank_client import connect, evaluate, lisp_string


def block_state(device):
    fields = list(map(int, (Path('/sys/block') / Path(device).name / 'stat').read_text().split()))
    return dict(reads=fields[0], read_bytes=fields[2] * 512, read_ms=fields[3], writes=fields[4], write_bytes=fields[6] * 512, write_ms=fields[7], flushes=fields[15] if len(fields)>15 else 0, flush_ms=fields[16] if len(fields)>16 else 0)


def pg_io(lab):
    return json.loads(lab.sql("select json_build_object('blocks_read',blks_read,'buffer_hits',blks_hit,'read_ms',blk_read_time,'write_ms',blk_write_time) from pg_stat_database where datname='postgres'"))


def profile_start():
    with connect(4005) as stream:
        evaluate(stream, '(require :sb-sprof)', 1)
        evaluate(stream, '(sb-sprof:start-profiling :mode :cpu :sample-interval 0.001 :max-samples 20000 :threads :all)', 2)


def profile_stop(path):
    with connect(4005) as stream:
        evaluate(stream, '(sb-sprof:stop-profiling)', 3)
        evaluate(stream, '(with-open-file (s ' + lisp_string(str(path)) + ' :direction :output :if-exists :supersede) (sb-sprof:report :type :flat :stream s))', 4)


def measure(lab, output, label, workload, scale, count, device, profiled=False, regions=None):
    assert re.fullmatch('[a-z0-9-]+', label)
    lab.sql('select pg_stat_reset()')
    before = lab.snapshot()
    block_before = block_state(device)
    if profiled:
        profile_start()
    cpu_before = bench.cpu_snapshot()
    started = time.monotonic()
    try:
        result = lab.docker('exec', lab.pg, 'pgbench', '-U', 'postgres', '-n', '-M', 'prepared',
            '-c', '1', '-j', '1', '-t', str(count), '--random-seed=42', '-r', '-l', '--log-prefix=/tmp/' + label,
            '-D', 'regions=' + str(regions or 100000 * scale // 4096), '-D', 'accounts=' + str(100000 * scale),
            '-D', 'branches=' + str(scale), '-D', 'tellers=' + str(10 * scale), '-f', '/tmp/' + workload,
            'postgres', timeout=900)
        cpu_after = bench.cpu_snapshot()
    finally:
        if profiled:
            profile_stop(output / (label + '-cpu.txt'))
    elapsed = time.monotonic() - started
    (output / (label + '.txt')).write_text(result + '\n')
    transactions = int(re.search(r'number of transactions actually processed:\s*(\d+)', result).group(1))
    assert transactions == count and not re.search(r'number of failed transactions:\s*[1-9]', result), result
    tps = float(re.search(r'^tps = ([0-9.]+)', result, re.M).group(1))
    log = lab.docker('exec', lab.pg, 'sh', '-c', 'cat /tmp/' + label + '.*')
    (output / (label + '-transactions.log')).write_text(log + '\n')
    latency = sorted(int(line.split()[2]) / 1000 for line in log.splitlines() if line.strip())
    assert len(latency) == count
    after = lab.snapshot()
    block_after = block_state(device)
    row = dict(label=label, workload=workload, profiled=profiled, transactions=count, tps=tps,
               cpu_usage=bench.cpu_interval(cpu_before, cpu_after),
               seconds=elapsed, pg_io=pg_io(lab), block_io={k: block_after[k]-block_before[k] for k in block_before},
               ceto_before=before, ceto_after=after,
               latency_ms={f'p{q}':latency[int((len(latency)-1)*q/100)] for q in (50,95,99)})
    print('MEASURE ' + json.dumps({k:row[k] for k in ('label','tps','latency_ms','pg_io','block_io')}), flush=True)
    return row


def restore_mode(lab, original, report, mode):
    old_prefix = 'ceto-' + report['attempt'][:12]
    lab.mode = mode
    lab.ceph = old_prefix + '-' + mode
    lab.state_directory = original / (mode + '-ceph')
    assert lab.docker('inspect', '--format', '{{.State.Running}}', lab.ceph) == 'false'
    lab.devices = []
    assert lab.docker('inspect','--format','{{.Image}}',lab.ceph)==report['images']['ceph']
    if mode == 'direct':
        bench.run(['modprobe','loop'])
        for i, name in enumerate(report['direct-queues']):
            device = '/dev/' + name
            assert not (Path('/sys/block') / name / 'loop/backing_file').exists()
            path = original / f'osd-{i}.raw'
            assert path.is_file()
            bench.run(['losetup','--sector-size','4096',device,str(path)])
            assert (Path('/sys/block') / name / 'loop/backing_file').read_text().strip() == str(path)
            lab.loops.append(device)
        lab.devices = list(lab.loops)
    else:
        azure = old_prefix + '-azure'
        assert lab.docker('inspect','--format','{{.State.Running}}',azure) == 'false'
        lab.docker('start',azure)
        lab.names.append(azure)
        def azure_ready():
            with socket.create_connection(('127.0.0.1',11000),timeout=1):return True
        bench.wait_for(azure_ready)
        cache_devices = report['cache-devices']
        bench.run(['modprobe','loop'])
        for i, device in enumerate(cache_devices):
            name = Path(device).name
            assert not (Path('/sys/block') / name / 'loop/backing_file').exists()
            path = original / f'cache-{i}.raw'
            assert path.is_file()
            bench.run(['losetup','--sector-size','4096',device,str(path)])
            assert (Path('/sys/block') / name / 'loop/backing_file').read_text().strip() == str(path)
            lab.loops.append(device)
        if lab.frontend == 'ublk': bench.run(['modprobe','ublk_drv'])
        lab.service = bench.Service(lab.root, 'ceto-' + report['attempt'], 1048576, cache_devices, cache_directory=original/'cache', frontend=lab.frontend)
        if lab.frontend == 'ublk':
            lab.devices = ['/dev/ublkb'+str(i) for i in range(3)]
        else:
            bench.run(['modprobe','nbd','nbds_max=3','max_part=0'])
            for i in range(3):
                device='/dev/nbd'+str(i)
                assert not (Path('/sys/block') / Path(device).name / 'pid').exists()
                log=(lab.root/f'kernel-nbd-{i}.log').open('w')
                child=subprocess.Popen(['python3',str(SOURCE/'scripts/integration/kernel-nbd.py'),'--run-id',lab.run_id,
                                         '--socket',f'/run/ceto/{i}.sock','--device',device],stdout=log,stderr=subprocess.STDOUT)
                lab.connectors.append(child)
                bench.wait_for(lambda: (Path('/sys/block')/Path(device).name/'pid').exists(),timeout=30)
                lab.devices.append(device)
        assert lab.service.command('limits 67108864') == 'OK'
    for device in lab.devices:
        (Path('/sys/block')/Path(device).name/'queue/max_sectors_kb').write_text('1024\n')
    lab.names.append(lab.ceph)
    lab.start_ceph()


def main(args):
    bench.guard(args.run_id)
    original=Path('/state/results')/args.attempt
    old=json.loads((original/'report.json').read_text())
    assert old['passed'] and old['run-id']==args.run_id and old['storage-format']==2
    assert old['machine-id']==Path('/etc/machine-id').read_text().strip()
    output=Path('/state/results')/args.diagnostic
    output.mkdir()
    report=dict(passed=False, original_attempt=args.attempt, run_id=args.run_id, cases=[],
                transactions=args.transactions, shared_buffers_mb=4, minimum_read_blocks=128,
                read_workload='4096-account range aggregates; Zipf 1.1 regions permuted across physical table',
                source=str(SOURCE), limitations=['component profiles are separate from timed results',
                                               'PostgreSQL buffer reads can hit the OS page cache'])
    print('RESULTS '+str(output),flush=True)
    lab=bench.Lab.__new__(bench.Lab)
    lab.frontend=old.get('frontend','nbd')
    lab.run_id=args.run_id;lab.attempt=args.diagnostic;lab.root=output;lab.images=old['images']
    lab.duration=10;lab.scales=[10];lab.catalog_bytes=1048576;lab.names=[];lab.loops=[];lab.devices=[]
    lab.connectors=[];lab.ceph=None;lab.pg=None;lab.service=None;lab.mode=None
    lab.state_directory=None;lab.mapped_rbd=None;lab.mounted_rbd=None;lab.report={}
    try:
        component=output/'local-flush';component.mkdir()
        bench.run(['sbcl','--noinform','--no-sysinit','--no-userinit','--disable-debugger','--script',str(SOURCE/'scripts/integration/local-flush.lisp')],cwd=SOURCE,env={**os.environ,'XDG_CACHE_HOME':'/var/cache/ceto-lisp','CETO_FLUSH_DIAGNOSTIC':str(component)+'/'},timeout=120)
        report['local-flush']=json.loads((component/'timing.json').read_text())
        if args.component_only:
            report['kind']='local-flush-component'
            report['passed']=True
            return
        for mode in ('direct','ceto'):
            print('RESTORE '+mode,flush=True)
            restore_mode(lab,original,old,mode)
            case=next(c for c in old['cases'] if c['mode']==mode and c['scale']==10)
            device=lab.map_rbd(case['rbd-image'])
            mount=output/('mount-'+mode);mount.mkdir()
            bench.run(['mount','-o','noatime',device,str(mount)]);lab.mounted_rbd=mount
            lab.pg_start(mount,'diagnose-'+mode,shared_buffers_mb=4)
            for name in ('tpcb.sql','account-ranges.sql'):
                lab.docker('cp',str(SOURCE/'scripts/integration'/name),lab.pg+':/tmp/'+name)
            # Cold reset on the exact owned image, with both payload/metadata
            # caches empty and the guest page cache dropped before restart.
            lab.sql('checkpoint');lab.docker('stop','--time','30',lab.pg)
            bench.run(['umount',str(mount)]);lab.mounted_rbd=None
            lab.ceph_command('unmap',device,'--options','noudev',tool='rbd');lab.mapped_rbd=None
            lab.stop_ceph()
            if lab.service:
                lab.service.drain()
                for command in ('cache 0','cache 67108864','metadata 0','metadata 1048576'):
                    assert lab.service.command(command)=='OK'
            bench.run(['sync']);Path('/proc/sys/vm/drop_caches').write_text('3\n')
            lab.start_ceph();device=lab.map_rbd(case['rbd-image'])
            bench.run(['mount','-o','noatime',device,str(mount)]);lab.mounted_rbd=mount
            lab.pg_start(mount,'diagnose-'+mode,shared_buffers_mb=4)
            for phase in ('cold','warm'):
                row=measure(lab,output,mode+'-range-'+phase,'account-ranges.sql',10,args.transactions,device)
                report['cases'].append(row)
                assert row['pg_io']['blocks_read']>=128, 'Range workload did not leave PostgreSQL buffers'
                assert row['block_io']['reads']>0, 'SQL read workload did not reach kernel RBD'
                if lab.service:
                    assert sum(y['io']['read-bytes']-x['io']['read-bytes'] for x,y in zip(row['ceto_before']['osds'],row['ceto_after']['osds']))>0
                (output/'report.json').write_text(json.dumps(report,indent=2)+'\n')
            # Keep the application hot set on SSD, then remove the OS page
            # cache outside timing to prove the local block path is exercised.
            measure(lab,output,mode+'-local-prime','account-ranges.sql',10,args.transactions,device,regions=8)
            if lab.service:
                lab.service.drain()
                assert lab.service.command('upload-off')=='OK'
            bench.run(['sync']);Path('/proc/sys/vm/drop_caches').write_text('1\n')
            row=measure(lab,output,mode+'-local-ssd-read','account-ranges.sql',10,args.transactions,device,regions=8)
            report['cases'].append(row)
            assert row['pg_io']['blocks_read']>=128 and row['block_io']['reads']>0
            if lab.service:
                row['object-requests-during-local-read']={k:row['ceto_after']['provider'][k]-row['ceto_before']['provider'][k] for k in ('gets','puts')}
                assert lab.service.command('upload-on')=='OK'
                lab.service.drain()
            totals_sql="select json_build_object('accounts',(select sum(abalance) from pgbench_accounts),'branches',(select sum(bbalance) from pgbench_branches),'tellers',(select sum(tbalance) from pgbench_tellers),'history',(select sum(delta) from pgbench_history),'transactions',(select count(*) from pgbench_history))"
            initial=json.loads(lab.sql(totals_sql))
            write_batches=1
            measure(lab,output,mode+'-writes-warmup','tpcb.sql',10,args.transactions,device)
            row=measure(lab,output,mode+'-writes','tpcb.sql',10,args.transactions,device)
            report['cases'].append(row)
            write_batches+=1
            if lab.service:
                lab.service.drain()
                assert lab.service.command('upload-off')=='OK'
                row=measure(lab,output,'ceto-writes-upload-off','tpcb.sql',10,args.transactions,device)
                report['cases'].append(row)
                write_batches+=1
                assert all(o['session']['dirty-bytes']<=67108864 for o in row['ceto_after']['osds'])
                assert lab.service.command('upload-on')=='OK'
                lab.service.drain()
                row=measure(lab,output,'ceto-writes-upload-on-warm','tpcb.sql',10,args.transactions,device)
                report['cases'].append(row)
                write_batches+=1
                # Separate diagnostic pass: profiler overhead is never mixed
                # with the unprofiled measurements above.
                measure(lab,output,'ceto-writes-profile','tpcb.sql',10,args.transactions,device,profiled=True)
                write_batches+=1
                lab.service.drain()
                assert lab.service.command('upload-off')=='OK'
                bench.run(['sync']);Path('/proc/sys/vm/drop_caches').write_text('1\n')
                measure(lab,output,'ceto-local-read-profile','account-ranges.sql',10,args.transactions,device,profiled=True,regions=8)
                assert lab.service.command('upload-on')=='OK'
                lab.service.drain()
            totals=json.loads(lab.sql(totals_sql))
            assert totals['accounts']==totals['branches']==totals['tellers']==totals['history'],totals
            assert totals['transactions']==initial['transactions']+args.transactions*write_batches
            lab.docker('restart',lab.pg)
            bench.wait_for(lambda:lab.sql('select 1')=='1')
            assert json.loads(lab.sql(totals_sql))==totals
            report.setdefault('integrity',[]).append(dict(mode=mode,totals=totals,settings={k:lab.sql('show '+k) for k in ('fsync','synchronous_commit','full_page_writes','data_checksums','shared_buffers','track_io_timing')}))
            lab.sql('checkpoint');lab.docker('stop','--time','30',lab.pg)
            bench.run(['umount',str(mount)]);lab.mounted_rbd=None
            lab.ceph_command('unmap',device,'--options','noudev',tool='rbd');lab.mapped_rbd=None
            lab.pg=None
            lab.end_mode()
        report['passed']=True
    except BaseException as exc:
        report['failure']=repr(exc)
        raise
    finally:
        (output/'report.json').write_text(json.dumps(report,indent=2)+'\n')
        try:lab.cleanup()
        except BaseException as exc:
            report['cleanup_failure']=repr(exc);report['passed']=False
            (output/'report.json').write_text(json.dumps(report,indent=2)+'\n')
        with tarfile.open(str(output)+'-reports.tar.gz','w:gz') as archive:
            for path in output.glob('*'):
                if path.is_file() and not path.is_symlink():archive.add(path,arcname=path.name)
        print('RESULTS '+str(output),flush=True)

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--run-id',required=True);p.add_argument('--attempt',required=True)
    p.add_argument('--diagnostic',required=True);p.add_argument('--transactions',type=int,default=200);p.add_argument('--component-only',action='store_true')
    a=p.parse_args()
    assert all(re.fullmatch('[a-f0-9]{32}',x) for x in (a.run_id,a.attempt,a.diagnostic))
    assert 20<=a.transactions<=200
    main(a)
