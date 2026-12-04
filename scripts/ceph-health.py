#!/usr/bin/env python3
import json
import subprocess
import sys

try:
    result = subprocess.run(
        ["ceph", "-c", "/state/ceph.conf", "osd", "stat", "--format", "json"],
        check=True, capture_output=True, timeout=7,
    )
    status = json.loads(result.stdout)
    ready = status["num_up_osds"] == 3 and status["num_in_osds"] == 3
    with open("/state/lab-ready"):
        pass
    sys.exit(0 if ready else 1)
except (OSError, ValueError, KeyError, subprocess.SubprocessError):
    sys.exit(1)
