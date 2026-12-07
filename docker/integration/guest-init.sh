#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
[[ $(cat /etc/ceto-e2e-guest) == CETO-QEMU-LAB-v1 ]]
[[ $(cat /sys/class/dmi/id/product_name) == 'Ceto integration VM' ]]
grep -Eq '(^| )ceto.e2e=[a-f0-9]{32}( |$)' /proc/cmdline
modprobe virtio_net
modprobe 9pnet_virtio
mount -t 9p -o trans=virtio,version=9p2000.L,ro ceto-share /share
for interface in /sys/class/net/*; do
  name=${interface##*/}
  [[ $name == lo ]] && continue
  ip link set "$name" up
  ip address add 10.0.2.15/24 dev "$name"
  ip route add default via 10.0.2.2 dev "$name"
  break
done
printf 'nameserver 10.0.2.3\n' > /etc/resolv.conf
install -m 600 /share/id_ed25519.pub /root/.ssh/authorized_keys
ssh-keygen -A
mkdir -p /run/sshd
cat /proc/cmdline > /run/ceto-ready
