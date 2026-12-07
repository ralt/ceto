# SPDX-License-Identifier: GPL-3.0-only
FROM debian:trixie@sha256:0d01188e8dd0ac63bf155900fad49279131a876a1ea7fac917c62e87ccb2732d
# Test-only guest: freeze the complete package set, including transitive deps.
COPY guest-packages.lock /guest-packages.lock
RUN apt-get update && DEBIAN_FRONTEND=noninteractive xargs -r apt-get install -y --no-install-recommends < /guest-packages.lock \
    && rm -rf /var/lib/apt/lists/*
COPY guest-init.sh /usr/local/sbin/ceto-guest-init
COPY guest-init.service /etc/systemd/system/ceto-guest-init.service
RUN chmod 755 /usr/local/sbin/ceto-guest-init \
    && mkdir -p /etc/systemd/system/multi-user.target.wants /root/.ssh /share /state \
    && ln -s /etc/systemd/system/ceto-guest-init.service /etc/systemd/system/multi-user.target.wants/ceto-guest-init.service \
    && mkdir -p /etc/systemd/system/ssh.service.d \
    && printf '[Unit]\nAfter=ceto-guest-init.service\nRequires=ceto-guest-init.service\n' > /etc/systemd/system/ssh.service.d/ceto.conf \
    && printf 'PermitRootLogin prohibit-password\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/ceto.conf \
    && echo 'CETO-QEMU-LAB-v1' > /etc/ceto-e2e-guest \
    && truncate -s 0 /etc/machine-id \
    && rm -f /etc/ssh/ssh_host_* \
    && dpkg-query -W > /root/guest-packages.tsv
CMD ["/sbin/init"]
