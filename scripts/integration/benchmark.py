#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Guest-only Ceph/RBD/PostgreSQL comparison with exact fixture ownership."""
import argparse
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import time
import uuid
from cpu_usage import snapshot as cpu_snapshot, interval as cpu_interval

SOURCE = Path(os.environ.get('CETO_LAB_SOURCE', '/share/.source'))
KEY = 'b2JqZWN0YmQtbGFiLXN0b3JhZ2Uta2V5LWRldmVsb3BtZW50LW9ubHk='


def guard(run_id):
    assert re.fullmatch('[a-f0-9]{32}', run_id)
    assert Path('/etc/ceto-e2e-guest').read_text().strip() == 'CETO-QEMU-LAB-v1'
    assert Path('/sys/class/dmi/id/product_name').read_text().strip() == 'Ceto integration VM'
    assert 'ceto.e2e=' + run_id in Path('/proc/cmdline').read_text().split()
    assert subprocess.check_output(['findmnt', '-n', '-o', 'SOURCE', '/'], text=True).strip() == '/dev/vda'


def run(command, *, timeout=120, capture=True, **kwargs):
    try:
        result = subprocess.run(command, check=True, timeout=timeout, text=True,
                                stdout=subprocess.PIPE if capture else None,
                                stderr=subprocess.PIPE if capture else None, **kwargs)
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f'{command[0]} failed: {(exc.stderr or "")[-4000:]}') from exc
    return result.stdout.strip() if capture else ''


def wait_for(function, timeout=120):
    deadline = time.monotonic() + timeout
    error = None
    while time.monotonic() < deadline:
        try:
            value = function()
            if value:
                return value
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
            error = exc
        time.sleep(0.5)
    raise TimeoutError(f'Guest fixture did not converge: {error}')


class Service:
    def __init__(self, directory, namespace, catalog_bytes, devices, *, cache_directory=None, frontend=None):
        self.frontend = frontend or os.environ.get('CETO_LAB_FRONTEND','ublk')
        assert self.frontend in ('ublk','nbd')
        self.log = (directory / 'service.log').open('w')
        cache = cache_directory or directory / 'cache'
        if cache_directory is None:
            cache.mkdir()
        else:
            assert cache.is_dir(), 'Resumption needs the original private cache directory'
            for index in range(3):
                for name in ('identity', 'owner', 'chunks'):
                    assert (cache / f'osd-{index}' / name).is_file(), 'Refuse to recreate missing resumed volume state'
        assert not Path('/run/ceto-service.pid').exists(), 'Another fixture service is still active'
        self.proc = subprocess.Popen(
            ['sbcl', '--dynamic-space-size', '3072', '--noinform', '--no-sysinit', '--no-userinit', '--disable-debugger',
             '--script', str(SOURCE / 'scripts/integration/ceto-service.lisp')], cwd=SOURCE,
            env={**os.environ, 'CETO_LAB_STATE': str(cache) + '/', 'CETO_LAB_NAMESPACE': namespace,
                 'XDG_CACHE_HOME': '/var/cache/ceto-lisp', 'CETO_LAB_SWANK': '1', 'CETO_LAB_METADATA_BYTES': str(catalog_bytes),
                 'CETO_LAB_CACHE_DEVICES': ','.join(devices), 'CETO_LAB_FRONTEND': self.frontend},
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True, bufsize=1)
        Path('/run/ceto-service.pid').write_text(str(self.proc.pid))
        (directory / 'service.pid').write_text(str(self.proc.pid))
        try:
            assert self.line(180) == 'READY'
        except BaseException:
            self.stop()
            raise

    def line(self, timeout=30):
        if not select.select([self.proc.stdout], [], [], timeout)[0]:
            raise TimeoutError('Ceto control timeout; see service.log')
        text = self.proc.stdout.readline().strip()
        assert text, 'Ceto exited; see service.log'
        return text

    def command(self, value):
        self.proc.stdin.write(value + '\n')
        self.proc.stdin.flush()
        return self.line()

    def state(self):
        text = self.command('state')
        assert text.startswith('STATE '), text
        return json.loads(text[6:])

    def drain(self):
        def ready():
            state = self.state()
            assert all(row['uploader']['running'] or row['session']['dirty-sectors'] == 0 for row in state['osds']), state
            return state if all(row['session']['dirty-sectors'] == 0 and row['uploader']['active'] == 0 for row in state['osds']) else None
        return wait_for(ready, timeout=600)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.stdin.write('stop\n')
            self.proc.stdin.flush()
            try:
                self.proc.wait(timeout=60)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=10)
        self.log.close()
        Path('/run/ceto-service.pid').unlink(missing_ok=True)


class Lab:
    def __init__(self, run_id, duration, scales, catalog_bytes):
        guard(run_id)
        self.frontend = os.environ.get("CETO_LAB_FRONTEND", "ublk")
        self.run_id = run_id
        self.attempt = uuid.uuid4().hex
        self.root = Path('/state/results') / self.attempt
        self.root.mkdir(parents=True)
        self.images = json.loads(Path('/share/images.json').read_text())
        self.duration = duration
        self.scales = scales
        self.catalog_bytes = catalog_bytes
        self.names = []
        self.loops = []
        self.devices = []
        self.connectors = []
        self.ceph = None
        self.pg = None
        self.service = None
        self.mapped_rbd = None
        self.mounted_rbd = None
        self.mode = None
        self.state_directory = None
        self.report = {'run-id': run_id, 'attempt': self.attempt, 'passed': False, 'cases': [],
                       'storage-format': 2, 'frontend': self.frontend, 'duration-seconds': duration, 'scales': scales, 'images': self.images,
                       'catalog-cache-byte-budget-per-osd': catalog_bytes, 'cache-bytes-per-osd': 64 * 1024 * 1024, 'pg-memory-limit': 128 * 1024 * 1024,
                       'resources': {'vcpus': os.cpu_count(), 'memory-mib': 8192, 'accelerator': 'kvm'},
                       'kernel': os.uname().release, 'machine-id': Path('/etc/machine-id').read_text().strip(),
                       'workload': 'TPC-B-style SQL, Zipf account locality 1.1, one client, seed 42',
                       'limitations': ['one physical host', 'short cold/warm runs, not sustainable throughput proof',
                                       'dataset size is not a measurement of active working-set size',
                                       'database/OS memory can hide some reads; inspect observed IO counters']}
        self.save()
        print('RESULTS ' + str(self.root), flush=True)

    def save(self):
        (self.root / 'report.json').write_text(json.dumps(self.report, indent=2) + '\n')

    def docker(self, *args, timeout=120, capture=True):
        return run(['docker', *args], timeout=timeout, capture=capture)

    def create_container(self, name, *args):
        assert name.startswith('ceto-' + self.attempt[:12] + '-')
        identifier = self.docker('run', '-d', '--name', name, *args)
        self.names.append(name)
        return name

    def ceph_command(self, *args, tool='ceph', timeout=60):
        return self.docker('exec', self.ceph, tool, '-c', '/state/ceph.conf', *args, timeout=timeout)

    def start_ceph(self):
        name = 'ceto-' + self.attempt[:12] + '-' + self.mode
        if self.ceph:
            self.docker('start', self.ceph)
        else:
            self.ceph = self.create_container(name, '--privileged', '--network', 'host',
                '-v', str(self.state_directory) + ':/state', '-v', '/dev:/dev', '-v', '/lib/modules:/lib/modules:ro',
                '-v', '/etc/ceto-e2e-guest:/etc/ceto-e2e-guest:ro', '-v', str(SOURCE / 'scripts') + ':/lab/scripts:ro',
                '-e', 'CETO_OSD_DEVICES=' + ','.join(self.devices), '-e', 'CETO_LAB_MANAGER=1', '--entrypoint', '/bin/bash', self.images['ceph'],
                '/lab/scripts/ceph-entrypoint.sh')
        sampled = [0.0]
        def ready():
            if self.service and time.monotonic() - sampled[0] > 10:
                state = self.service.state()
                (self.root / 'latest-ceto-state.json').write_text(json.dumps(state, indent=2) + '\n')
                print('CETO ' + json.dumps([row['session']['dirty-bytes'] for row in state['osds']]), flush=True)
                sampled[0] = time.monotonic()
            result = subprocess.run(['docker', 'exec', self.ceph, 'python3', '/lab/scripts/ceph-health.py'], timeout=12)
            return result.returncode == 0
        wait_for(ready, timeout=300)
        self.ceph_command('osd', 'pool', 'set', 'rbd', 'pg_num', '8')
        self.ceph_command('osd', 'pool', 'set', 'rbd', 'size', '3')
        self.ceph_command('osd', 'pool', 'set', 'rbd', 'min_size', '2')
        def clean_pgs():
            value = json.loads(self.ceph_command('pg', 'ls-by-pool', 'rbd', '--format', 'json'))
            pgs = value['pg_stats'] if isinstance(value, dict) else value
            return len(pgs) == 8 and all(pg['state'] == 'active+clean' for pg in pgs)
        wait_for(clean_pgs, timeout=180)
        (self.root / (self.mode + '-osds.json')).write_text(self.ceph_command('osd', 'metadata', '--format', 'json') + '\n')
        print('CEPH READY ' + self.mode, flush=True)

    def stop_ceph(self):
        if self.ceph:
            self.docker('stop', '--time', '60', self.ceph, timeout=90)

    def begin_mode(self, mode):
        print('BEGIN ' + mode, flush=True)
        self.mode = mode
        self.ceph = None
        self.state_directory = self.root / (mode + '-ceph')
        self.state_directory.mkdir()
        if mode == 'direct':
            run(['modprobe', 'loop'])
            for i in range(3):
                path = self.root / f'osd-{i}.raw'
                with path.open('wb') as stream:
                    stream.truncate(8 * 1024**3)
                device = run(['losetup', '--sector-size', '4096', '--find', '--show', str(path)])
                assert re.fullmatch('/dev/loop[0-9]+', device), device
                self.loops.append(device)
                assert Path('/sys/block/' + Path(device).name + '/loop/backing_file').read_text().strip() == str(path)
            self.devices = list(self.loops)
        else:
            namespace = 'ceto-' + self.attempt
            azure_state = self.root / 'azurite'
            azure_state.mkdir()
            self.create_container('ceto-' + self.attempt[:12] + '-azure', '--network', 'host',
                '-e', 'AZURITE_ACCOUNTS=ceto:' + KEY, '-v', str(azure_state) + ':/data', self.images['azurite'],
                'azurite-blob', '--blobHost', '127.0.0.1', '--blobPort', '11000', '--location', '/data', '--disableTelemetry')
            wait_for(lambda: socket.socket().connect_ex(('127.0.0.1', 11000)) == 0)
            # Reuse the Azure SDK already approved and pinned in the lab tools.
            script = "from azure.storage.blob import BlobServiceClient; import sys; BlobServiceClient(account_url='http://127.0.0.1:11000/ceto',credential=" + repr(KEY) + ",api_version='2023-11-03').create_container(sys.argv[1])"
            self.docker('run', '--rm', '--network', 'host', '--entrypoint', 'python', self.images['tools'], '-c', script, namespace)
            # Exercise the actual block-device cache backend, not a file-only
            # shortcut: these loop devices belong to this guarded guest fixture.
            cache_devices = []
            run(['modprobe', 'loop'])
            for i in range(3):
                path = self.root / f'cache-{i}.raw'
                with path.open('wb') as stream:
                    stream.truncate(128 * 1024**2)
                device = run(['losetup', '--sector-size', '4096', '--find', '--show', str(path)])
                assert re.fullmatch('/dev/loop[0-9]+', device), device
                assert Path('/sys/block/' + Path(device).name + '/loop/backing_file').read_text().strip() == str(path)
                self.loops.append(device)
                cache_devices.append(device)
            self.report['cache-devices'] = cache_devices
            self.report['cache-device-bytes-per-osd'] = 128 * 1024**2
            if self.frontend == 'ublk': run(['modprobe','ublk_drv'])
            self.service = Service(self.root, namespace, self.catalog_bytes, cache_devices, frontend=self.frontend)
            if self.frontend == 'ublk':
                self.devices = ['/dev/ublkb'+str(i) for i in range(3)]
                for device in self.devices:
                    assert int(run(['blockdev','--getsize64',device])) == 8*1024**3
            else:
                self.devices = ['/dev/nbd' + str(i) for i in range(3)]
                run(['modprobe', 'nbd', 'nbds_max=3', 'max_part=0'])
                for i, device in enumerate(self.devices):
                    assert not Path('/sys/block/' + Path(device).name + '/pid').exists()
                    log = (self.root / f'kernel-nbd-{i}.log').open('w')
                    connector = subprocess.Popen(['python3', str(SOURCE / 'scripts/integration/kernel-nbd.py'),
                                                 '--run-id', self.run_id, '--socket', f'/run/ceto/{i}.sock', '--device', device],
                                                stdout=log, stderr=subprocess.STDOUT)
                    self.connectors.append(connector)
                    def connected():
                        assert connector.poll() is None, f'Kernel connector failed; see kernel-nbd-{i}.log'
                        return Path('/sys/block/' + Path(device).name + '/pid').exists()
                    wait_for(connected, timeout=30)
                    assert int(run(['blockdev', '--getsize64', device])) == 8 * 1024**3
        for device in self.devices:
            (Path('/sys/block') / Path(device).name / 'queue/max_sectors_kb').write_text('1024\n')
            (Path('/sys/block') / Path(device).name / 'queue/rotational').write_text('0\n')
        self.report[mode + '-queues'] = {Path(device).name: {name: (Path('/sys/block') / Path(device).name / 'queue' / name).read_text().strip() for name in ['logical_block_size', 'physical_block_size', 'rotational', 'write_cache', 'max_sectors_kb']} for device in self.devices}
        self.start_ceph()

    def map_rbd(self, name):
        run(['modprobe', 'rbd'])
        device = self.ceph_command('map', 'rbd/' + name, '--device-type', 'krbd', '--options', 'noudev,osd_request_timeout=30,mount_timeout=30', tool='rbd')
        assert re.fullmatch('/dev/rbd[0-9]+', device), device
        wait_for(lambda: Path(device).exists())
        number = Path(device).name[3:]
        assert Path('/sys/bus/rbd/devices/' + number + '/name').read_text().strip() == name
        assert Path('/sys/bus/rbd/devices/' + number + '/pool').read_text().strip() == 'rbd'
        self.mapped_rbd = device
        return device

    def sql(self, sql):
        return self.docker('exec', self.pg, 'psql', '-X', '-U', 'postgres', '-At', '-v', 'ON_ERROR_STOP=1', '-c', sql)

    def pg_start(self, mount, label, shared_buffers_mb=4):
        if self.pg:
            self.docker('start', self.pg)
        else:
            self.pg = self.create_container('ceto-' + self.attempt[:12] + '-pg-' + label,
                '--network', 'host', '--memory', '128m', '--memory-swap', '128m', '--shm-size', '32m',
                '-e', 'POSTGRES_HOST_AUTH_METHOD=trust', '-e', 'POSTGRES_INITDB_ARGS=--data-checksums',
                '-e', 'PGDATA=/var/lib/postgresql/data/pgdata',
                '-v', str(mount) + ':/var/lib/postgresql/data', self.images['postgres'],
                '-c', 'listen_addresses=127.0.0.1', '-c', 'shared_buffers=' + str(shared_buffers_mb) + 'MB', '-c', 'track_io_timing=on', '-c', 'work_mem=1MB',
                '-c', 'maintenance_work_mem=16MB', '-c', 'max_connections=16', '-c', 'autovacuum=off',
                '-c', 'max_wal_size=64MB', '-c', 'min_wal_size=32MB', '-c', 'checkpoint_timeout=30s',
                '-c', 'fsync=on', '-c', 'synchronous_commit=on', '-c', 'full_page_writes=on')
        # The image briefly starts a temporary initdb server. It can answer SQL
        # before shutting down, so wait for the final PID-1 postgres process.
        def ready():
            self.docker('exec', self.pg, 'sh', '-c',
                        'test "$(head -n 1 "$PGDATA/postmaster.pid" 2>/dev/null)" = 1')
            return self.sql('select 1') == '1'
        wait_for(ready, timeout=180)
        assert self.sql('show data_checksums') == 'on'
        for setting in ['fsync', 'synchronous_commit', 'full_page_writes']:
            assert self.sql('show ' + setting) == 'on', setting
        assert self.sql('show data_directory') == '/var/lib/postgresql/data/pgdata'
        mounted = json.loads(self.docker('inspect', self.pg))[0]['Mounts']
        assert any(row['Source'] == str(mount) and row['Destination'] == '/var/lib/postgresql/data' for row in mounted)

    def snapshot(self):
        return self.service.state() if self.service else {}

    def phase(self, case, scale, phase):
        self.sql("select pg_stat_reset();")
        before = self.snapshot()
        cpu_before = cpu_snapshot()
        started = time.monotonic()
        text = self.docker('exec', self.pg, 'pgbench', '-U', 'postgres', '-T', str(self.duration), '-c', '1', '-j', '1',
            '-n', '-M', 'prepared', '--random-seed=42', '-r', '-l', '--log-prefix=/tmp/ceto-' + phase,
            '-D', 'accounts=' + str(100000 * scale), '-D', 'branches=' + str(scale), '-D', 'tellers=' + str(10 * scale),
            '-f', '/tmp/tpcb.sql', 'postgres', timeout=self.duration + 120)
        elapsed = time.monotonic() - started
        (case / (phase + '.txt')).write_text(text + '\n')
        transactions = int(re.search(r'number of transactions actually processed:\s*(\d+)', text).group(1))
        assert transactions > 0 and not re.search(r'number of failed transactions:\s*[1-9]', text), text
        tps = float(re.search(r'^tps = ([0-9.]+)', text, re.M).group(1))
        log = self.docker('exec', self.pg, 'sh', '-c', 'cat /tmp/ceto-' + phase + '.*')
        (case / (phase + '-transactions.log')).write_text(log + '\n')
        latencies = sorted(int(line.split()[2]) / 1000 for line in log.splitlines() if line.strip())
        assert len(latencies) == transactions
        percentile = lambda q: latencies[min(len(latencies) - 1, int((len(latencies) - 1) * q))]
        io = json.loads(self.sql("select json_build_object('blocks_read',blks_read,'buffer_hits',blks_hit,'commits',xact_commit) from pg_stat_database where datname='postgres'"))
        result = {'transactions': transactions, 'tps': tps, 'wall-seconds': elapsed,
                  'latency-ms': {'p50': percentile(.50), 'p95': percentile(.95), 'p99': percentile(.99)},
                  'database-io': io, 'ceto-before': before, 'ceto-after': self.snapshot(),
                  'cpu-usage': cpu_interval(cpu_before, cpu_snapshot())}
        print(f'PHASE {self.mode} scale={scale} {phase}: {tps:.2f} tps', flush=True)
        return result

    def case(self, scale):
        label = self.mode + '-' + str(scale)
        directory = self.root / label
        directory.mkdir()
        name = 'pg-' + self.attempt[:12] + '-' + label
        self.ceph_command('create', 'rbd/' + name, '--size', '2048', '--image-feature', 'layering', tool='rbd')
        device = self.map_rbd(name)
        mount = self.root / ('mount-' + label)
        mount.mkdir()
        run(['mkfs.ext4', '-q', '-F', '-m', '0', '-E', 'nodiscard,lazy_itable_init=0,lazy_journal_init=0', device], timeout=180)
        run(['mount', '-o', 'noatime', device, str(mount)])
        self.mounted_rbd = mount
        assert run(['findmnt', '-n', '-o', 'SOURCE', '--target', str(mount)]) == device
        self.pg = None
        self.pg_start(mount, label)
        self.docker('exec', self.pg, 'pgbench', '-U', 'postgres', '-i', '-s', str(scale), 'postgres', timeout=1800)
        self.docker('cp', str(SOURCE / 'scripts/integration/tpcb.sql'), self.pg + ':/tmp/tpcb.sql')
        size = int(self.sql("select pg_database_size('postgres')"))
        self.sql('checkpoint')
        self.docker('stop', '--time', '30', self.pg, timeout=60)
        run(['umount', str(mount)])
        self.mounted_rbd = None
        self.ceph_command('unmap', device, '--options', 'noudev', tool='rbd')
        self.mapped_rbd = None
        self.stop_ceph()
        if self.service:
            self.service.drain()
            assert self.service.command('metadata 0') == 'OK'
            assert self.service.command('metadata ' + str(self.catalog_bytes)) == 'OK'
            assert self.service.command('cache 0') == 'OK'
            assert self.service.command('cache 67108864') == 'OK'
            assert self.service.command('limits 67108864') == 'OK'
        # Guest-only reset. The host's cache and devices remain untouched.
        run(['sync'])
        Path('/proc/sys/vm/drop_caches').write_text('3\n')
        self.start_ceph()
        device = self.map_rbd(name)
        run(['mount', '-o', 'noatime', device, str(mount)])
        self.mounted_rbd = mount
        self.pg_start(mount, label)
        result = {'mode': self.mode, 'scale': scale, 'database-bytes': size, 'rbd-image': name,
                  'cache-ratio': size / (64 * 1024 * 1024), 'device': device,
                  'version': self.sql('select version()'), 'phases': {}}
        result['phases']['cold'] = self.phase(directory, scale, 'cold')
        result['phases']['warm'] = self.phase(directory, scale, 'warm')
        totals_sql = """select json_build_object(
 'accounts',(select sum(abalance) from pgbench_accounts),
 'branches',(select sum(bbalance) from pgbench_branches),
 'tellers',(select sum(tbalance) from pgbench_tellers),
 'history',(select coalesce(sum(delta),0) from pgbench_history),
 'transactions',(select count(*) from pgbench_history))"""
        totals = json.loads(self.sql(totals_sql))
        assert totals['accounts'] == totals['branches'] == totals['tellers'] == totals['history'], totals
        assert totals['transactions'] == sum(row['transactions'] for row in result['phases'].values()), totals
        self.docker('restart', self.pg, timeout=60)
        wait_for(lambda: self.sql('select 1') == '1')
        assert json.loads(self.sql(totals_sql)) == totals
        result['totals-after-restart'] = totals
        result['durability'] = {key: self.sql('show ' + key) for key in ['fsync', 'synchronous_commit', 'full_page_writes', 'data_checksums']}
        self.docker('stop', '--time', '30', self.pg, timeout=60)
        run(['umount', str(mount)])
        self.mounted_rbd = None
        self.ceph_command('unmap', device, '--options', 'noudev', tool='rbd')
        self.mapped_rbd = None
        if self.service:
            start = time.monotonic()
            result['after-drain'] = self.service.drain()
            result['drain-seconds'] = time.monotonic() - start
        self.pg = None
        self.report['cases'].append(result)
        self.save()

    def end_mode(self):
        self.stop_ceph()
        if self.service:
            self.service.drain()
            if self.frontend == 'nbd':
                for device in self.devices:
                    run(['nbd-client', '-d', device])
            for connector in self.connectors:
                assert connector.wait(timeout=10) == 0
            self.connectors = []
            self.service.stop()
            self.service = None
        for device in self.loops:
            run(['losetup', '--detach', device])
        self.loops = []
        self.devices = []
        self.ceph = None

    def cleanup(self):
        # Preserve every container, disk, cache and SQL log. Stop only exact names
        # returned for this attempt; never enumerate/remove unrelated resources.
        # Release this attempt's filesystem/client while its OSDs are alive.
        # A failed run can leave pending kernel IO; the outer runner still stops
        # this entire private VM and preserves the original disk for inspection.
        if self.pg:
            subprocess.run(['docker', 'stop', '--time', '10', self.pg], timeout=30,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if self.mounted_rbd:
            subprocess.run(['umount', str(self.mounted_rbd)], timeout=30,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if self.mapped_rbd and self.ceph:
            try:
                self.ceph_command('unmap', self.mapped_rbd, '--options', 'noudev', tool='rbd', timeout=30)
            except (RuntimeError, subprocess.SubprocessError):
                pass
        for name in reversed(self.names):
            subprocess.run(['docker', 'logs', name], stdout=(self.root / (name + '.log')).open('w'), stderr=subprocess.STDOUT)
            subprocess.run(['docker', 'stop', '--time', '10', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        for connector in self.connectors:
            if connector.poll() is None:
                subprocess.run(['nbd-client', '-d', '/dev/nbd' + str(self.connectors.index(connector))], timeout=10)
                try:
                    connector.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    connector.kill()
                    connector.wait(timeout=10)
        if self.service:
            self.service.stop()

    def execute(self, modes):
        monitor_log = (self.root / 'guest-vmstat.log').open('w')
        monitor = subprocess.Popen(['vmstat', '-w', '-t', '1'], stdout=monitor_log, stderr=subprocess.STDOUT)
        try:
            print('LOAD IMAGES', flush=True)
            existing = subprocess.run(['docker', 'image', 'inspect', *self.images.values()], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if existing.returncode:
                self.docker('load', '-i', '/share/images.tar', timeout=300)
            for mode in modes:
                self.begin_mode(mode)
                for scale in self.scales:
                    self.case(scale)
                self.end_mode()
            self.report['passed'] = True
        except BaseException as exc:
            self.report['failure'] = repr(exc)
            raise
        finally:
            monitor.terminate(); monitor.wait(timeout=10); monitor_log.close()
            self.save()
            try:
                self.cleanup()
            except BaseException as exc:
                self.report['cleanup-error'] = repr(exc)
                self.report['passed'] = False
                self.save()
            import tarfile
            with tarfile.open(str(self.root) + '-reports.tar.gz', 'w:gz') as archive:
                for pattern in ['*.json', '*.log', '*/*.txt', '*/*-transactions.log']:
                    for path in self.root.glob(pattern):
                        if path.is_file() and not path.is_symlink():
                            archive.add(path, arcname=str(path.relative_to(self.root)), recursive=False)
            print('RESULTS ' + str(self.root), flush=True)

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--run-id', required=True)
    parser.add_argument('--duration', type=int, default=10)
    parser.add_argument('--scales', type=int, nargs='+', default=[1, 10])
    parser.add_argument('--catalog-cache-bytes', type=int, default=1048576)
    parser.add_argument('--modes', choices=['direct', 'ceto'], nargs='+', default=['direct', 'ceto'])
    args = parser.parse_args()
    assert 1 <= args.duration <= 3600 and all(1 <= scale <= 50 for scale in args.scales)
    assert 0 <= args.catalog_cache_bytes <= 16777216
    Lab(args.run_id, args.duration, args.scales, args.catalog_cache_bytes).execute(args.modes)
