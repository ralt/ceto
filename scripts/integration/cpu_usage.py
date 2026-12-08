# SPDX-License-Identifier: GPL-3.0-only
"""Bounded /proc interval counters for the local benchmark; vmstat keeps samples."""
from pathlib import Path
import time


def snapshot():
    cpus = {}
    for line in Path('/proc/stat').read_text().splitlines():
        fields = line.split()
        if fields and fields[0].startswith('cpu'):
            # Guest times are already included in user/nice; do not count twice.
            cpus[fields[0]] = list(map(int, fields[1:9]))
    pressure = {}
    for kind in ('cpu', 'io', 'memory'):
        path = Path('/proc/pressure') / kind
        if path.exists():
            pressure[kind] = int(path.read_text().splitlines()[0].split('total=')[1])
    return dict(seconds=time.monotonic(), cpus=cpus, pressure=pressure)


def interval(before, after):
    seconds = after['seconds'] - before['seconds']
    assert seconds > 0
    rows = {}
    for name, end in after['cpus'].items():
        ticks = [y-x for x,y in zip(before['cpus'][name], end)]
        total = sum(ticks)
        if total:
            rows[name] = dict(busy_percent=100*(total-ticks[3]-ticks[4]-ticks[7])/total,
                              idle_percent=100*ticks[3]/total,
                              iowait_percent=100*ticks[4]/total,
                              steal_percent=100*ticks[7]/total)
    return dict(seconds=seconds, aggregate=rows.pop('cpu'), per_vcpu=rows,
                pressure_some_percent={k:100*(v-before['pressure'][k])/(seconds*1000000)
                                       for k,v in after['pressure'].items()})
