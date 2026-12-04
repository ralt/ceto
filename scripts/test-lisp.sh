#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."
export XDG_CACHE_HOME="${CETO_LISP_CACHE:-/tmp/ceto-lisp-cache}"
sbcl --noinform --no-sysinit --no-userinit --disable-debugger --script tests/run.lisp "$@"
exec python3 tests/crash.py
