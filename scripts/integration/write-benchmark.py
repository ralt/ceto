#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Guest-only write experiments on the same Ceph/RBD/PostgreSQL fixture."""
import argparse
import json
import time
from pathlib import Path
import benchmark as bench
import diagnose

class WriteLab(bench.Lab):
    def __init__(self,*args,hot_accounts=None,focused_upload=False,**kwargs):
        super().__init__(*args,**kwargs)
        self.hot_accounts=hot_accounts
        self.focused_upload=focused_upload
        self.coalesce_ms=0
        self.report["hot-account-limit"]=hot_accounts
        self.configuration=(1,8,2,128)
        self.round=0
        self.profiled_configurations=set()
        self.report['kind']='write-concurrency-and-mapping-buffering'
        self.report['workload']='TPC-B-style SQL, Zipf account locality 1.1, varying clients, seed 42'
        self.report['focused-upload']=focused_upload
        self.report['write-experiments']=[]
        self.report['write-profiles']=[]

    def configure(self,scale,configuration):
        writers,depth,uploaders,maps=configuration
        if self.mode!='ceto':return
        self.service.drain()
        if configuration[:2]!=self.configuration[:2]:
            # Never remove a frontend below a mounted consumer. Checkpoint and
            # stop PostgreSQL, unmap RBD and stop Ceph before changing exports.
            device=self.mapped_rbd;mount=self.mounted_rbd
            self.sql('checkpoint');self.docker('stop','--time','30',self.pg)
            bench.run(['umount',str(mount)]);self.mounted_rbd=None
            self.ceph_command('unmap',device,'--options','noudev',tool='rbd');self.mapped_rbd=None
            self.stop_ceph();self.service.drain()
            assert self.service.command(f'writers {writers} {depth}')=='OK'
            self.start_ceph();new=self.map_rbd(self.sweep_image)
            assert new==device,'The owned RBD device number changed'
            bench.run(['mount','-o','noatime',new,str(mount)]);self.mounted_rbd=mount
            self.pg_start(mount,'writers-'+str(self.round))
            self.docker('cp',str(bench.SOURCE/'scripts/integration/tpcb.sql'),self.pg+':/tmp/tpcb.sql')
        if uploaders!=self.configuration[2]:assert self.service.command('uploaders '+str(uploaders))=='OK'
        assert self.service.command('mapping '+str(maps))=='OK'
        self.configuration=configuration

    def phase(self,case,scale,phase,clients=1):
        if phase=='cold':
            # Seed the SQL working set before comparing steady writes. Keep the
            # cold transactions in the final integrity accounting.
            self.sweep_image='pg-'+self.attempt[:12]+'-'+self.mode+'-'+str(scale)
            return super().phase(case,scale,phase,accounts=self.hot_accounts)
        if self.mode=='direct':
            variants=[((1,8,2,0),c) for c in (1,4,8,8,4,1)]
        else:
            variants=[(config,c) for config in ((1,8,2,0),(1,8,2,128),(1,8,2,512),(1,32,2,512),(4,32,2,512)) for c in (1,4,8)]
            variants += [((4,32,1,512),4),((4,32,4,512),4),((1,8,2,0),4),((1,8,2,512),4)]
        if self.focused_upload:
            if self.mode=='direct':variants=[((1,8,2,512),c) for c in (4,8,8,4)]
            else:variants=[((1,8,u,512),c) for u,delay in ((2,0),(2,100),(2,250),(1,100),(4,100),(2,0)) for c in (4,8)]
        total=0;started=time.monotonic();previous=None
        for variant_index,(config,count) in enumerate(variants):
            self.round+=1;self.configure(scale,config)
            if self.focused_upload and self.service:
                delay=(0,100,250,100,100,0)[variant_index//2]
                if delay!=self.coalesce_ms:
                    assert self.service.command('coalesce '+str(delay))=='OK'
                    self.coalesce_ms=delay
            if config!=previous or (self.focused_upload and self.service and count==4):
                seconds=self.duration;self.duration=5
                try:total+=super().phase(case,scale,'warmup-'+str(self.round),clients=count,accounts=self.hot_accounts)['transactions']
                finally:self.duration=seconds
                if self.service:self.service.drain()
            label='write-'+str(self.round)+'-c'+str(count)
            row=super().phase(case,scale,label,clients=count,accounts=self.hot_accounts)
            row.update(mode=self.mode,scale=scale,writers=config[0],queue_depth=config[1],uploaders=config[2],mapping_cache_entries=config[3],coalesce_ms=self.coalesce_ms)
            total+=row['transactions']
            if self.service:
                drain_started=time.monotonic();row['after-drain']=self.service.drain()
                row['drain-seconds']=time.monotonic()-drain_started
                row['drain-amortized-tps']=row['transactions']/(row['wall-seconds']+row['drain-seconds'])
            self.report['write-experiments'].append(row);self.save()
            if not self.focused_upload and self.mode=='ceto' and count==4 and config in ((1,8,2,0),(1,8,2,512),(4,32,2,512)) and config not in self.profiled_configurations:
                # Separate profile; never include instrumented TPS in results.
                self.profiled_configurations.add(config)
                path=case/(label+'-cpu.txt');seconds=self.duration;self.duration=5
                diagnose.profile_start()
                try:
                    profile=super().phase(case,scale,label+'-profile',clients=count,accounts=self.hot_accounts)
                    total+=profile['transactions'];self.report['write-profiles'].append(dict(label=label,transactions=profile['transactions']))
                finally:diagnose.profile_stop(path);self.duration=seconds
                self.service.drain()
            previous=config
        return dict(transactions=total,seconds=time.monotonic()-started,kind='sweep-accounting-only')

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--run-id',required=True);parser.add_argument('--duration',type=int,default=20)
    parser.add_argument('--scale',type=int,default=1);parser.add_argument('--hot-accounts',type=int)
    parser.add_argument('--focused-upload',action='store_true');parser.add_argument('--attempt');parser.add_argument('--diagnostic')
    args=parser.parse_args();assert 10<=args.duration<=60 and 1<=args.scale<=10
    assert args.hot_accounts is None or 1<=args.hot_accounts<=100000*args.scale
    if args.attempt:
        bench.guard(args.run_id)
        original=Path('/state/results')/args.attempt
        old=json.loads((original/'report.json').read_text())
        assert old['passed'] and old['run-id']==args.run_id and old['storage-format']==2 and old['frontend']=='ublk'
        assert old['machine-id']==Path('/etc/machine-id').read_text().strip()
        lab=WriteLab(args.run_id,args.duration,[args.scale],1048576,hot_accounts=args.hot_accounts,focused_upload=args.focused_upload,attempt=args.diagnostic)
        lab.report['resumed-from']=args.attempt
        lab.execute(['direct','ceto'],restore=lambda mode:diagnose.restore_mode(lab,original,old,mode))
    else:
        WriteLab(args.run_id,args.duration,[args.scale],1048576,hot_accounts=args.hot_accounts,focused_upload=args.focused_upload).execute(['direct','ceto'])
