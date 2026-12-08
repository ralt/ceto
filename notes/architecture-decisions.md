# Architecture decisions

## Native ublk frontend

The Linux frontend now uses ublk, with Ceto's engine and live operational state
remaining in SBCL. The integration lab and runtime use ublk exclusively. The NBD implementation,
wire codecs, APIs, compatibility branches and harness were removed after the
comparison. Earlier reports and source hashes remain evidence; bulky source snapshots and
VM disks were removed after verification. See [the cleanup record](validation-evidence.md#artifact-cleanup-after-verification).

This changes the earlier decision to retain NBD: the user chose to accept a small
native bridge to remove the socket transport. Performance is measured separately;
removing sockets does not remove cache, object-publication or Ceph transaction
work, and is not by itself evidence of a faster PostgreSQL workload.

We reuse pinned libublksrv and liburing rather than implement Linux ring layouts
or the ublk control protocol in Lisp. The `cl-io-uring` repository reviewed had no
implementation; `cluring` had experimental raw SBCL io_uring code, but neither
provided an established ublk lifecycle implementation. The bridge uses bundled
SBCL `sb-alien`, without another Lisp dependency. Native inputs are locked in
`native/deps.lock`; `scripts/native-build.sh` keeps sources and libraries inside
the project. The current lock/build targets Debian amd64.

### Concurrency and memory

Each volume has one hardware queue, eight active tags and at most 1 MiB per
request: 8 MiB of foreign payload buffers, independent of disk capacity. One
native thread owns the ring. Three Lisp workers separately handle READ, WRITE
and FLUSH. A fixed tag table connects them; there are no foreign callbacks into
Lisp and no socket. Transfers copy between stable foreign memory and temporarily
pinned Lisp vectors. Active Lisp request buffers have their own bounded counts.

One queue matches the engine's serialized cache cursor and update lock. Adding
queues now would multiply buffers and scheduling without making that engine
parallel. Slow remote reads and write-admission waits have separate workers from
FLUSH. Requests admitted by the kernel can still occupy all queue tags; this is
bounded backpressure, not a guarantee of unlimited independent read admission.
Uploads continue to derive work from durable cache mappings, never this tag table.

WRITE completes after coherent local data/mappings; a subsequent FLUSH persists
completed writes. The device advertises a volatile cache and no FUA, discard or
transparent request reissue. The Linux block layer supplies flushes. Different
operation workers may service an already pending FLUSH before an unaccepted
WRITE; completed writes remain covered by the engine's session lock and sync.

### Teardown and recovery

Stopping first closes admission, wakes blocked writers and drains active Lisp
workers before stopping the driver. Buffers remain allocated if draining times
out. Concurrent stop calls serialize. Device deletion is asynchronous because a
consumer may still hold the stopped block device open; synchronous deletion would
wait for that consumer and deadlock shutdown.

A service death makes kernel IO fail. Restart validates the original dirty cache
before exposing a new device. Explicit dead-export cleanup requires a dead prior
PID and the exact 48-bit instance token retained in kernel userspace flags. It
holds the exclusive character-device reference through inspection and deletion,
protecting against device-ID reuse. Kernel release can lag process exit; cleanup
may retry a refusal, without weakening those identity checks.

Kernel tests exercise direct IO, concurrent byte-model writes, read/flush progress
under admission pressure, slow-read isolation, concurrent shutdown, process death
at acknowledged and unacknowledged boundaries, and corrupt-map attachment refusal
for 512-byte and 4 KiB logical sectors. See `notes/validation-evidence.md` for
receipts and `notes/postgresql.md` for workload results.

### Costs retained below Ceph

BlueStore's `KernelDevice::flush()` serializes flushes and avoids redundant syncs;
Ceto likewise syncs only changed local state. BlueStore's transaction batching and
RocksDB work still run above Ceto. Removing a socket cannot remove that work, and
Ceto must still preserve the local durability promised to BlueStore. Any further
optimization needs measured benefit and crash-recovery validation.

Sources reviewed: [kernel ublk interface](https://docs.kernel.org/6.18/block/ublk.html),
[pinned libublksrv](https://github.com/ublk-org/ublksrv/tree/4a67931ff8339aa051449f3088acdcf448ac6aa4),
[cluring](https://github.com/mbrock/cluring),
[cl-io-uring](https://github.com/muxtor-open/cl-io-uring), and local Ceph source
`src/blk/kernel/KernelDevice.cc` and `src/os/bluestore/BlueStore.cc`.
