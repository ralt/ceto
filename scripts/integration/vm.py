#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Local KVM fixture. No host block devices, mounts or module changes."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
CACHE = ROOT / 'artifacts/.integration'
IMAGES = [
    'quay.io/ceph/ceph:v19.2.3@sha256:af0c5903e901e329adabe219dfc8d0c3efc1f05102a753902f33ee16c26b6cee',
    'postgres:16@sha256:fe03a7605299a34ddf5e4f285dff78c3d7190a576b3c6b46f2fcff69f4bffd54',
    'mcr.microsoft.com/azure-storage/azurite:3.35.0@sha256:647c63a91102a9d8e8000aab803436e1fc85fbb285e7ce830a82ee5d6661cf37',
    'ceto-lab-tools:dev',
]

def run(args, **kw):
    return subprocess.run(args, check=True, **kw)

def output(args):
    return subprocess.check_output(args, text=True).strip()


def snapshot_source(source, dependency_source=None):
    """Curated, immutable source snapshot; exclude credentials and live data."""
    source.mkdir(parents=True, exist_ok=True)
    paths = set(output(['git', 'ls-files', '-z']).split('\0'))
    for folder in ['src', 'tests', 'native', 'scripts/integration', 'docker/integration']:
        paths.update(str(p.relative_to(ROOT)) for p in (ROOT / folder).rglob('*') if p.is_file() and '__pycache__' not in p.parts)
    for name in paths:
        if not name or not (ROOT / name).is_file():
            continue
        target = source / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / name, target)
    native = ROOT / 'artifacts/.native'
    if native.is_dir():
        target = source / 'artifacts/.native'
        target.mkdir(parents=True, exist_ok=True)
        for path in native.iterdir():
            if path.is_file(): shutil.copyfile(path, target / path.name)
            elif path.name == 'licenses': shutil.copytree(path, target / path.name)
    if dependency_source:
        assert dependency_source.is_dir()
        (source / '.qlot').symlink_to(os.path.relpath(dependency_source, source))
    else:
        shutil.copytree(ROOT / '.qlot', source / '.qlot', symlinks=True)


def boot(*, vcpus=12, memory_mib=8192):
    assert 1 <= vcpus <= len(os.sched_getaffinity(0)), "Refuse CPU overcommit beyond host affinity"
    assert 4096 <= memory_mib <= 16384
    if not os.access('/dev/kvm', os.R_OK | os.W_OK):
        raise RuntimeError('KVM access is required for comparable local timings')
    spec = importlib.util.spec_from_file_location('guest_builder', ROOT / 'scripts/integration/build-image.py')
    builder = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(builder)
    image = builder.build()
    run_id = uuid.uuid4().hex
    directory = ROOT / 'artifacts/integration' / run_id
    share = directory / 'share'
    source = share / '.source'
    source.mkdir(parents=True)
    snapshot_source(source)
    key = directory / 'id_ed25519'
    run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(key)])
    shutil.copyfile(str(key) + '.pub', share / 'id_ed25519.pub')
    source_hashes = {str(path.relative_to(source)): hashlib.sha256(path.read_bytes()).hexdigest() for path in source.rglob('*') if path.is_file() and '.qlot' not in path.relative_to(source).parts}
    (share / 'source-sha256.json').write_text(json.dumps(source_hashes, indent=2) + '\n')
    ids = [output(['docker', 'image', 'inspect', '--format', '{{.Id}}', image]) for image in IMAGES]
    bundle = CACHE / ('images-' + hashlib.sha256(''.join(ids).encode()).hexdigest()[:20] + '.tar')
    if not bundle.exists():
        run(['docker', 'save', '-o', str(bundle), *ids])
    os.link(bundle, share / 'images.tar')
    (share / 'images.json').write_text(json.dumps(dict(zip(['ceph', 'postgres', 'azurite', 'tools'], ids)), indent=2) + '\n')
    overlay = directory / 'guest.qcow2'
    run(['qemu-img', 'create', '-f', 'qcow2', '-F', 'raw', '-b', str(image / 'base.raw'), str(overlay)], stdout=subprocess.DEVNULL)
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    command = [
        'qemu-system-x86_64', '-enable-kvm', '-cpu', 'host', '-m', str(memory_mib), '-smp', str(vcpus),
        '-name', 'ceto-' + run_id, '-smbios', 'type=1,product=Ceto integration VM',
        '-kernel', str(image / 'vmlinuz'), '-initrd', str(image / 'initrd.gz'),
        '-append', 'root=/dev/vda rw console=ttyS0 ceto.e2e=' + run_id,
        '-drive', 'file=' + str(overlay) + ',if=virtio,format=qcow2,cache=none',
        '-netdev', f'user,id=net0,hostfwd=tcp:127.0.0.1:{port}-:22', '-device', 'virtio-net-pci,netdev=net0',
        '-virtfs', 'local,path=' + str(share) + ',mount_tag=ceto-share,security_model=none,readonly=on',
        '-display', 'none', '-monitor', 'none', '-serial', 'file:' + str(directory / 'serial.log'),
        '-pidfile', str(directory / 'qemu.pid'), '-daemonize',
    ]
    run(command)
    manifest = {'run-id': run_id, 'directory': str(directory), 'ssh-port': port, 'image': str(image),
                'resources': {'accelerator': 'kvm', 'memory-mib': memory_mib, 'vcpus': vcpus,
                              'host-available-logical-cpus': len(os.sched_getaffinity(0))}, 'images': dict(zip(['ceph', 'postgres', 'azurite', 'tools'], ids)),
                'source-head': output(['git', 'rev-parse', 'HEAD']),
                'tracked-source-dirty': bool(output(['git', 'diff', '--name-only', 'HEAD'])),
                'qemu-version': output(['qemu-system-x86_64', '--version']).splitlines()[0], 'command': command}
    (directory / 'vm.json').write_text(json.dumps(manifest, indent=2) + '\n')
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        result = subprocess.run(ssh_command(manifest, ['test -f /run/ceto-ready']), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if result.returncode == 0:
            print('VM ready: ' + str(directory), flush=True)
            return directory
        time.sleep(1)
    terminate(manifest)
    raise RuntimeError('Guest did not become ready; preserved serial log: ' + str(directory / 'serial.log'))


def resume(directory):
    """Boot the original private disk/path again; never copy a dirty cache."""
    manifest = json.loads((directory / 'vm.json').read_text())
    assert directory.resolve() == Path(manifest['directory']).resolve()
    pid_path = directory / 'qemu.pid'
    if pid_path.exists():
        if (Path('/proc') / pid_path.read_text().strip()).exists():
            raise RuntimeError('Fixture PID is still live; refuse a second boot')
        pid_path.unlink()
    run(manifest['command'])
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        ready = subprocess.run(ssh_command(manifest, ['test -f /run/ceto-ready']),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if ready.returncode == 0:
            return manifest
        time.sleep(1)
    terminate(manifest)
    raise RuntimeError('Original VM did not resume; inspect its serial log')


def ssh_command(manifest, command):
    directory = Path(manifest['directory'])
    return ['ssh', '-F', '/dev/null', '-i', str(directory / 'id_ed25519'), '-p', str(manifest['ssh-port']),
            '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=accept-new',
            '-o', 'UserKnownHostsFile=' + str(directory / 'known_hosts'), '-o', 'ConnectTimeout=3',
            'root@127.0.0.1', *command]


def terminate(manifest):
    directory = Path(manifest['directory'])
    pid_path = directory / 'qemu.pid'
    if not pid_path.exists():
        return
    pid = int(pid_path.read_text())
    process = Path('/proc') / str(pid)
    if not process.exists():
        return
    try:
        arguments = (process / 'cmdline').read_bytes().split(b'\0')
        executable = Path(os.readlink(process / 'exe')).name
    except FileNotFoundError:
        return
    expected = ('ceto-' + manifest['run-id']).encode()
    if expected not in arguments or executable != 'qemu-system-x86_64':
        raise RuntimeError('Refusing to terminate a process outside this exact VM fixture')
    os.kill(pid, signal.SIGTERM)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['boot', 'resume', 'ssh', 'stop'])
    parser.add_argument('directory', nargs='?', type=Path)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.action == 'boot':
        boot()
        return
    if args.action == 'resume':
        resume(args.directory)
        return
    manifest = json.loads((args.directory / 'vm.json').read_text())
    if args.action == 'ssh':
        run(ssh_command(manifest, args.command))
    else:
        # Shutdown only the named fixture via its private SSH identity.
        guard = f"grep -q 'ceto.e2e={manifest['run-id']}' /proc/cmdline && systemctl poweroff"
        try:
            subprocess.run(ssh_command(manifest, [guard]), timeout=10)
        except subprocess.TimeoutExpired:
            pass
        time.sleep(2)
        terminate(manifest)

if __name__ == '__main__':
    main()
