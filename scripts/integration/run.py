#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Run the real local benchmark in a fresh guest and retain all evidence."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tarfile
import time
import vm


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--write-sweep',action='store_true',help='Compare bounded writers, queues, uploads and SQL clients at scale 1')
    parser.add_argument('--force-backend',action='store_true',help='Clear BlueStore caches for a separate backend-path control')
    parser.add_argument('--read-regression',action='store_true',help='Check SQL cache hits and larger-than-cache reads, idle and with concurrent uploads')
    parser.add_argument('--duration', type=int, default=10)
    parser.add_argument('--scales', type=int, nargs='+', default=[1, 10])
    parser.add_argument('--catalog-cache-bytes', type=int, default=1048576)
    parser.add_argument('--vcpus', type=int, default=12)
    args = parser.parse_args()
    assert 1 <= args.duration <= 3600 and args.scales and all(1 <= scale <= 50 for scale in args.scales)
    assert 0 <= args.catalog_cache_bytes <= 16777216
    assert not args.force_backend or args.read_regression
    assert not (args.write_sweep and args.read_regression), 'Choose one experiment'
    directory = vm.boot(vcpus=args.vcpus)
    manifest = json.loads((directory / 'vm.json').read_text())
    script = 'read-regression.py' if args.read_regression else ('write-benchmark.py' if args.write_sweep else 'benchmark.py')
    command = 'python3 /share/.source/scripts/integration/'+script+' --run-id ' + manifest['run-id']
    command += ' --duration ' + str(args.duration)
    if args.force_backend:command+=' --force-backend'
    if not (args.write_sweep or args.read_regression):
        command += ' --scales ' + ' '.join(map(str,args.scales))
        command += ' --catalog-cache-bytes ' + str(args.catalog_cache_bytes)
    elif args.write_sweep: assert 10<=args.duration<=60
    with (directory / 'host-vmstat.log').open('w') as stream:
        host_monitor = subprocess.Popen(['vmstat', '-w', '-t', '1'], stdout=stream, stderr=subprocess.STDOUT)
    remote_directory = None
    result = None
    try:
        with (directory / 'benchmark.log').open('w') as log:
            child = subprocess.Popen(vm.ssh_command(manifest, [command]), stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, text=True, bufsize=1)
            for line in child.stdout:
                print(line, end='', flush=True)
                log.write(line)
                log.flush()
                match = re.fullmatch(r'RESULTS (/state/results/[a-f0-9]{32})\n', line)
                if match:
                    remote_directory = match.group(1)
            result = child.wait()
        if remote_directory:
            archive_path = directory / 'reports.tar.gz'
            with archive_path.open('wb') as stream:
                copied = subprocess.run(vm.ssh_command(manifest, ['cat ' + remote_directory + '-reports.tar.gz']), stdout=stream)
            if copied.returncode == 0:
                reports = directory / 'reports'
                reports.mkdir()
                with tarfile.open(archive_path) as archive:
                    archive.extractall(reports, filter='data')
                report = json.loads((reports / 'report.json').read_text())
                assert report['passed'] and result == 0, 'Benchmark failed; private VM and logs retained'
                print('Benchmark report: ' + str(reports / 'report.json'))
            else:
                raise RuntimeError('Guest failed before creating its report archive; inspect preserved VM and benchmark.log')
        if result or not remote_directory:
            raise RuntimeError('Benchmark failed or produced no report; inspect ' + str(directory / 'benchmark.log'))
    finally:
        host_monitor.terminate()
        host_monitor.wait(timeout=10)
        # Stop exactly this fixture; retain the disk, private cache identity,
        # source snapshot and logs. No cache payload is copied onto another host.
        guard = "grep -q 'ceto.e2e=" + manifest['run-id'] + "' /proc/cmdline && systemctl poweroff"
        try:
            subprocess.run(vm.ssh_command(manifest, [guard]), timeout=10, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            pass
        time.sleep(2)
        vm.terminate(manifest)
        print('VM fixture retained: ' + str(directory))

if __name__ == '__main__':
    main()
