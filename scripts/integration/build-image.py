#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build a private guest disk without mounting or modifying host devices."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import uuid

ROOT = Path(__file__).resolve().parents[2]
CACHE = ROOT / 'artifacts/.integration'
CACHE.mkdir(parents=True, exist_ok=True)

def run(args, **kw):
    return subprocess.run(args, check=True, **kw)

def output(args):
    return subprocess.check_output(args, text=True).strip()

def build():
    tag = 'ceto-integration-guest:local'
    run(['docker', 'build', '-t', tag, str(ROOT / 'docker/integration')])
    image = output(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag])
    kernel = os.uname().release
    boot = Path('/boot') / ('vmlinuz-' + kernel)
    assert boot.is_file(), boot
    checksum = hashlib.sha256(boot.read_bytes()).hexdigest()
    fingerprint = (ROOT / 'scripts/integration/initramfs-init').read_bytes() + Path(__file__).read_bytes()
    digest = hashlib.sha256((image + checksum).encode() + fingerprint).hexdigest()[:20]
    target = CACHE / ('image-' + digest)
    target.mkdir(exist_ok=True)
    if (target / 'ready.json').exists():
        return target
    shutil.copyfile(boot, target / 'vmlinuz')
    shutil.copyfile(ROOT / 'scripts/integration/initramfs-init', target / 'init')
    container = 'ceto-guest-export-' + uuid.uuid4().hex
    run(['docker', 'create', '--name', container, tag], stdout=subprocess.DEVNULL)
    try:
        run(['docker', 'export', '-o', str(target / 'rootfs.tar'), container])
    finally:
        run(['docker', 'rm', container], stdout=subprocess.DEVNULL)
    # Export/mkfs runs in an ordinary container with no host device access.
    script = r'''
set -eu
mkdir /rootfs
tar -xf /work/rootfs.tar -C /rootfs
mkdir -p /rootfs/lib/modules
cp -a /kernel-modules /rootfs/lib/modules/"$CETO_KERNEL"
truncate -s 40G /work/base.raw
mkfs.ext4 -q -F -d /rootfs /work/base.raw
mkdir -p /ramfs/bin /ramfs/lib/modules/"$CETO_KERNEL" /ramfs/dev /ramfs/proc /ramfs/sys /ramfs/newroot
cp /bin/busybox /ramfs/bin/busybox
cp /work/init /ramfs/init
chmod 755 /ramfs/init
# Keep module dependency paths unchanged and decompress them for BusyBox modprobe.
for module in virtio_blk ext4; do
  modprobe -d /rootfs --set-version "$CETO_KERNEL" --show-depends "$module" |
  while read action source rest; do
    [ "$action" = insmod ] || continue
    relative=${source#*/lib/modules/}
    destination=/ramfs/lib/modules/${relative%.xz}
    mkdir -p "$(dirname "$destination")"
    case "$source" in *.xz) xz -dc "$source" > "$destination";; *) cp "$source" "$destination";; esac
  done
done
cp /kernel-modules/modules.builtin* /ramfs/lib/modules/"$CETO_KERNEL"/
touch /ramfs/lib/modules/"$CETO_KERNEL"/modules.order
depmod -b /ramfs "$CETO_KERNEL"
(cd /ramfs && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -1) > /work/initrd.gz
cp /rootfs/root/guest-packages.tsv /work/guest-packages.tsv
chown "$CETO_UID:$CETO_GID" /work/base.raw /work/initrd.gz /work/guest-packages.tsv
'''
    run(['docker', 'run', '--rm', '-e', 'CETO_KERNEL=' + kernel,
         '-e', 'CETO_UID=' + str(os.getuid()), '-e', 'CETO_GID=' + str(os.getgid()),
         '-v', str(target) + ':/work', '-v', '/lib/modules/' + kernel + ':/kernel-modules:ro',
         tag, '/bin/bash', '-c', script])
    (target / 'ready.json').write_text(json.dumps({'builder-image': image, 'kernel': kernel, 'kernel-sha256': checksum}, indent=2) + '\n')
    return target

if __name__ == '__main__':
    print(build())
