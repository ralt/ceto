#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Apply reviewed SDK fixes to the project's locked dependency, never shared files."""
from pathlib import Path
import subprocess
import shutil

root = Path(__file__).resolve().parents[1]
revision = (root / 'patches/zs3.revision').read_text().strip()
source = root / '.qlot/dists/zs3/software' / ('zs3-' + revision)
patch = root / 'patches/zs3.patch'
local = (root / '.qlot').resolve()
for name in ['package.lisp', 'request.lisp', 'response.lisp', 'interface.lisp']:
    path = source / name
    if not path.is_file() or not path.resolve().is_relative_to(local):
        raise SystemExit('ZS3 source is missing or shared; install the locked source project-locally')
args = ['git', '-C', str(root), 'apply', '--directory=' + str(source.relative_to(root))]
receipt = root / '.qlot/ceto-patches/zs3.patch'
if subprocess.run(args + ['--reverse', '--check', str(patch)], capture_output=True).returncode == 0:
    print('ZS3: reviewed patch already applied')
else:
    previous = receipt if receipt.is_file() else None
    if previous:
        subprocess.run(args + ['--reverse', '--check', str(previous)], check=True)
        subprocess.run(args + ['--reverse', str(previous)], check=True)
    try:
        subprocess.run(args + ['--check', str(patch)], check=True)
        subprocess.run(args + [str(patch)], check=True)
    except BaseException:
        if previous:
            subprocess.run(args + [str(previous)], check=True)
        raise
    print('ZS3: applied reviewed patch')
receipt.parent.mkdir(exist_ok=True)
shutil.copyfile(patch, receipt)
