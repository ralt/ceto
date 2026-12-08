#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Test-only Linux attachment glue. libnbd negotiates; kernel handles all IO.

Debian's nbd-client 3.26.1 does not request block-size constraints. Reuse libnbd's
negotiator rather than weakening Ceto or implementing another wire protocol.
"""
import argparse
import ctypes as C
import ctypes.util
import errno
import fcntl
import os
from pathlib import Path
import re
from benchmark import guard

parser = argparse.ArgumentParser()
parser.add_argument('--expected-bytes',type=int,default=8*1024**3)
parser.add_argument('--expected-sector',type=int,choices=[512,4096],default=4096)
parser.add_argument('--run-id', required=True)
parser.add_argument('--socket', required=True)
parser.add_argument('--device', required=True)
args = parser.parse_args()
guard(args.run_id)
assert re.fullmatch('/dev/nbd[0-2]', args.device)
assert args.socket == '/run/ceto/' + args.device[-1] + '.sock'
assert not Path('/sys/block/' + Path(args.device).name + '/pid').exists()
lib = C.CDLL(ctypes.util.find_library('nbd'), use_errno=True)

def bind(name, result, *arguments):
    method = getattr(lib, name)
    method.restype = result
    method.argtypes = arguments
    return method

create = bind('nbd_create', C.c_void_p)
close = bind('nbd_close', None, C.c_void_p)
error = bind('nbd_get_error', C.c_char_p)
name = bind('nbd_set_export_name', C.c_int, C.c_void_p, C.c_char_p)
structured = bind('nbd_set_request_structured_replies', C.c_int, C.c_void_p, C.c_bool)
full_info = bind('nbd_set_full_info', C.c_int, C.c_void_p, C.c_bool)
connect = bind('nbd_connect_unix', C.c_int, C.c_void_p, C.c_char_p)
block = bind('nbd_get_block_size', C.c_int64, C.c_void_p, C.c_int)
size = bind('nbd_get_size', C.c_int64, C.c_void_p)
flush = bind('nbd_can_flush', C.c_int, C.c_void_p)
socket_fd = bind('nbd_aio_get_fd', C.c_int, C.c_void_p)

def check(result):
    if result < 0:
        raise RuntimeError(error().decode())
    return result

handle = create()
assert handle
fd = None
try:
    check(name(handle, b'ceto'))
    check(structured(handle, False))
    check(full_info(handle, True))
    check(connect(handle, args.socket.encode()))
    minimum = check(block(handle, 0))
    maximum = check(block(handle, 2))
    length = check(size(handle))
    assert minimum == args.expected_sector and maximum == 1048576 and length == args.expected_bytes
    assert check(flush(handle)) == 1
    network = check(socket_fd(handle))
    os.set_blocking(network, True)
    fd = os.open(args.device, os.O_RDWR)
    fcntl.ioctl(fd, 0xab00, network)                # NBD_SET_SOCK
    fcntl.ioctl(fd, 0xab01, minimum)                # NBD_SET_BLKSIZE
    fcntl.ioctl(fd, 0xab07, length // minimum)      # NBD_SET_SIZE_BLOCKS
    fcntl.ioctl(fd, 0xab0a, 1 | 4)                 # HAS_FLAGS | SEND_FLUSH, no FUA
    fcntl.ioctl(fd, 0xab09, 120)                   # NBD_SET_TIMEOUT
    print('READY', flush=True)
    try:
        fcntl.ioctl(fd, 0xab03)                    # NBD_DO_IT: kernel owns data path
    except OSError as exc:
        if exc.errno not in (errno.EPIPE, errno.ENOTCONN):
            raise
finally:
    if fd is not None:
        try:
            fcntl.ioctl(fd, 0xab04)                # NBD_CLEAR_SOCK
        except OSError:
            pass
        os.close(fd)
    close(handle)
