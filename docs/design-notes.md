---
---
# Protocol design notes

[The architecture](architecture.md) explains the choices; these are their
implementation constraints. [Validation](../notes/validation-evidence.md) records actual evidence.

## Block-device semantics

| Operation | Contract |
| --- | --- |
| WRITE | Copy aligned bytes into their local cache slots and publish coherent local mappings before replying |
| FLUSH | Make all relevant accepted writes and their mappings durable on the cache device |
| READ | Return a coherent local/backing view; only known remote holes become zeros |
| Restart | Validate ownership and mappings, recover dirty sectors and reconcile prepared jobs |

Unflushed writes may survive a crash. Ceto supplies disk semantics, not an
application transaction manager; BlueStore handles its own transaction recovery.

The logical sector size is persisted and advertised through ublk. It is separate
from 64 KiB local slot granularity and remote chunk size. Requests are bounded to
1 MiB and must fit the volume and negotiated alignment. Unsupported flags and
malformed requests fail without desynchronizing subsequent commands.

## Write backpressure

Before changing bytes, check the entire request against dirty-slot space,
dirty-sector admission and available reusable slots. Overwriting an existing
dirty sector does not consume another history record. A capacity rejection leaves
accepted writes flushable.

Waiters must have bounded payload reservations. Keep READ and FLUSH available
while write admission waits. Publication makes slots reusable only after the
catalog is durable and only for covered sequences; newer writes remain dirty.
Notify waiting block frontends when capacity is released or limits change.

Physical cache capacity, slot metadata, dirty sectors, read scratch space, active
upload buffers and frontend queues have independent budgets. Logical volume size
cannot imply a payload-sized RAM allocation. Recovery streams bounded metadata.

## Ownership and recovery

A remote dirty marker identifies the cache and owner before writable attachment.
The cache device and private metadata directory have exclusive local locks.
Owner records bind the volume/cache IDs, Linux machine identity and original
paths. Missing or changed required state fails attachment, never stale recovery
from an older remote disk image. Distributed takeover and clean detach remain
unfinished.

Clean cached bytes are disposable and invalidated on restart. Dirty sectors are
renumbered above saved publication and prepared-job sequences, then synced before
exposing the session. This prevents a recovered old job from cleaning in-place
bytes that changed after its snapshot.

## Concurrency and publication

Network IO, hashing and publication syncs run outside foreground write locks.
A bounded local copy pins a snapshot briefly. Prepared jobs are fixed disk slots,
not a RAM backlog; worker count bounds both buffers and snapshots.

Remote replacement is conditional on the expected provider version. Lost replies
are ambiguous and must reconcile against the prepared body. Catalog publication
precedes local clean-state changes. A waiting remote read gets a turn before
another transfer group, preserving a coherent generation without starving reads.

## Runtime and dependencies

Use the native SBCL service and the approved ecosystem libraries. Keep fixed
binary layouts declarative, validate lengths before allocation, and use bounded
array copies for payloads. Runtime dependencies load through the main ASDF system
so it can be saved as an application image; FiveAM remains test-only.

An opt-in loopback Swank listener supports live inspection and profiling. Expose
bounded counters and synchronized controls; request attempts are observations,
not provider billing. Keep SDK patches project-local and dependencies locked
through Qlot. Run harnesses locally, with all kernel/device operations confined
to the guarded KVM lab.

## Native frontend scheduling

The default Linux frontend uses a pinned libublksrv/liburing bridge, one queue
and eight fixed request tags. Stable foreign buffers are owned by the queue
thread; Lisp workers borrow them only until completion. READ, WRITE and FLUSH
have separate workers. Waiting for write capacity holds one bounded request,
not an upload backlog. `notify-block-capacity` wakes frontend admission after
publication or a policy change. More hardware queues are deferred while cache
updates still serialize in the engine.

The device advertises a volatile write cache, no FUA and no discard. Completed
writes precede a subsequent flush through the session mutex. Stopping drains
workers before driver cancellation; foreign buffers outlive every borrower.
Deletion uses the async kernel command while retaining the exclusive control
reference, so an open consumer descriptor cannot deadlock teardown. Process
death fails IO; explicit dead-device cleanup verifies PID death and the exact
export token. See the [internal concurrency review](../notes/architecture-decisions.md).

## Disk durability boundary

Ceto advertises a volatile write cache. A completed WRITE makes bytes visible;
it need not survive power loss. A completed FLUSH persists all prior completed
writes and their required mappings on the local device. Later writes may be
included but are not promised until a subsequent flush. Upload completion is
separate. FUA is not advertised, so Linux uses flush ordering instead.

This follows the consumer boundary in Ceph's
`src/blk/kernel/KernelDevice.cc`: asynchronous write completion is separated from
`flush()`, whose mutex serializes flush callers and whose `fdatasync()` makes
preceding IO stable. Ceto must still persist its own mapping metadata; BlueStore's
checksums and replication do not excuse acknowledging a flush early.

## Buffered mappings and concurrent sync

Ordinary WRITE completion has normal volatile write-cache semantics. A changed
FLUSH drains pending mapping records, finishes buffered device output and captures
a sequence/mutation frontier under the update locks. It then syncs the pinned
file descriptor under a separate flush/lifecycle mutex, allowing later writes to
proceed. Completion acknowledges only the captured sequence and leaves the cache
changed if any device or mapping mutation occurred during the sync. Close and
administrative cache clearing use that same lifecycle guard; a stale session
cannot release a replacement session's device.

The decoded mapping cache is direct-mapped and bounded independently of SSD size:
128 entries by default, configurable from zero (disabled) through 512. Dirty
records write back on eviction and before FLUSH. Checksums are verified on load
and recovery; a trusted cached record can delay discovery of later on-disk damage
until reload. Required corrupt metadata is never interpreted as an empty map.
There is no volatile upload backlog: flushed pending work remains recoverable
from disk. Unflushed mapping changes may disappear on restart, like other
unflushed disk writes.

A dirty sector retains its modification epoch across overwrites until a local
upload snapshot is captured. Snapshot capture advances a RAM frontier while
holding the cache lock. The first subsequent write to a covered dirty sector gets
an epoch above that frontier; further writes can share it until another snapshot.
New dirty sectors always receive a new epoch. Publication cleans only epochs
covered by its snapshot. Recovery still renumbers dirty sectors above every
prepared/published job before exposure. This reduces metadata write amplification
without allowing an old upload to clean newer flushed data.

The ublk frontend permits one to eight write workers within its fixed queue
budget. READ and FLUSH have separate workers. More writers do not remove the
cache cursor lock; they can overlap request preparation and let an already dirty
overwrite progress while another writer waits for dirty-space admission. Queue
depth and writer count bound foreign and Lisp buffers separately.
