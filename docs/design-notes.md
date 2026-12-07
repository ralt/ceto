---
---
# Design notes

Read the short [architecture](architecture.md) first. These are implementation
constraints, not a finished protocol or claims about code that already exists.
The [persistence protocol](persistence.md) distinguishes the implemented local
format and metadata transition from the remaining ownership and service work.

## Design choices

- General-purpose block volumes; Ceph BlueStore is the first consumer. Preserve
  its RBD features, replication, placement and recovery without modifying Ceph.
- Native Common Lisp service on SBCL, exposed through Linux NBD, with
  provider-neutral object-storage adapters.
- Local instance SSD is a durable write-back tier while it exists, not merely a
  disposable clean cache. Bulk capacity lives in object storage.
- A successful NBD flush needs LOCAL persistence, not synchronous remote upload.
- Losing a dirty local disk is an OSD disk failure. Ceph rebuilds it using its
  existing redundancy. Ordinary restart with the disk intact does not require
  backfill merely because Ceto restarted.
- Do not replicate Ceto journals. That would require a separate Ceto-to-Ceto
  protocol, placement, membership, fencing and recovery, independent of Ceph.

## Native SBCL runtime

Live inspection and code changes are part of the operating model. Expose volume
identity, durable/upload frontiers, queue sizes and ownership state as inspectable
Lisp objects. Change operational policies through synchronized entry points;
changes to disk formats or durability rules require an explicit transition.
The [operations interface](operations.md) now provides an opt-in loopback Swank
listener for Emacs, bounded aggregate counters and usage-based cost estimates.
Preload the server and its REPL extensions in the main runtime; open sockets only
on request. Keep observed request attempts separate from provider billing, and
never infer remote storage consumption from journal or logical-volume capacity.

SBCL also provides a path from interactive development to specialized native
code. Use profiling and compiler diagnostics to find hot paths, then specialize
octet arrays and numeric operations with type declarations where measurements
justify it. Inspect generated code when useful. Preserve runtime validation at
protocol and disk-format boundaries; optimization must not weaken their checks.

Use a bounded request reader and a separate write-admission worker, with uploader
work independent of both. Keep binary buffers bounded and measure allocation,
GC pauses and end-to-end latency under sustained load. Translate request failures
into NBD errors; supervise workers so an unexpected condition cannot silently
leave a volume serving incomplete state.

Start with a local Unix socket, one data connection, fixed-newstyle negotiation
and simple replies. Implement READ, WRITE, FLUSH and disconnect; decline optional
features explicitly. Validate against existing libnbd clients before kernel NBD
and Ceph integration. The [evaluation](validation.md#sbcl-service-evaluation)
used a separate prototype, not a production journal or ownership protocol.

nbdkit's synchronous callbacks share a fixed worker pool per connection. In the
evaluation, blocking all workers in write admission also blocked later reads and
flushes. A native server gives Ceto control over that scheduling. The existing
Common Lisp NBD library can inform the implementation, but is not adopted as an
unchanged dependency.

## Block-device contract

| Operation | Success means |
| --- | --- |
| WRITE | Bytes accepted and visible to subsequent ordered reads. Without FUA, durability may await a flush. |
| FLUSH | All relevant previously completed writes are locally stable and recoverable from the local journal. |
| WRITE with FUA | This write is locally stable; does not implicitly flush all previous writes. |
| READ | Resolve the newest accepted bytes from overlay, cache/journal or remote state. |
| Missing/corrupt committed bytes | Return an error; never manufacture zeros. |
| Unallocated range | Return zeros according to the volume's mapping. |

Start with one connection, READ, WRITE and FLUSH. Advertise only implemented
NBD features. Add FUA, TRIM, WRITE_ZEROES and multi-connection coherence later.
TRIM is a discard hint; WRITE_ZEROES has stronger semantics. Validate framing,
maximum request length and alignment before allocating buffers or doing I/O.

The reference Ceph checkout uses 4 KiB backend alignment by default, but writes
may span many blocks. The kernel can split/merge requests. An NBD write boundary
is not an S3/Azure object boundary. Protect BlueStore's block, DB and WAL together
initially; do not put required metadata on separately unprotected storage.

Persist logical sector size as volume identity (4 KiB default; configurable per
volume), and require cache, journal and remote geometry to agree. It is separate
from the journal's 1 MiB record-data cap and future remote chunk sizes. NBD must
negotiate and enforce minimum alignment, preferred size and maximum payload;
the internal journal's byte-range interface is not an NBD alignment policy.

## Local journal and read overlay

Define a versioned frame containing volume UUID, cache incarnation, writer epoch,
sequence, operation, offset, length, payload and integrity check. Records contain
actual bytes. Bound lengths; detect torn tails and reject corruption inside a
known committed boundary. Define the atomic-write unit and recovery behaviour
before implementing persistence.

On writes, append records and update a range overlay. On flush, capture a sequence
boundary, persist records plus the information needed to replay that boundary,
and acknowledge only once the local device has honoured the persistence request.
Persist newly created journal files and directory entries too where necessary.
Persisting only data without its mapping is insufficient.

Group commit may satisfy several waiters. Recovery may include writes whose
replies were lost, but cannot omit a successful flush on a surviving local disk.
An upload of version N must never mark a newer overwrite N+1 clean. Dirty cache
entries cannot be evicted until their journal or remote representation is safe.

The session overlay stores sector-to-journal references in a bounded CL hash
table; payloads remain on SSD. Recovery streams records. Reads capture references
under the session lock, then perform local/backing I/O outside it. Index entries
and read buffers have budgets independent of volume and journal capacity. See
[the read contract and RAM limits](persistence.md#read-overlay).

## Object representation and upload

Define a common Lisp interface with Amazon S3, Azure Blob Storage and Google
Cloud Storage adapters, plus local test backends. Required primitives include immutable create, read/range-read, opaque
version tokens, atomic conditional publication and deletion. Native HTTP and
crypto probes passed with Drakma and Ironclad. The [runtime adapters](cloud-adapters.md)
use locked dependencies and explicit credential callbacks; production credential
discovery/refresh integrations remain separate. Check each
concrete provider's visibility and atomicity.
Do not emulate compare-and-swap with HEAD followed by unconditional PUT. Reject
unsupported capabilities or explicitly choose another metadata authority.
An ETag is not a portable content checksum. The [SDK evaluation](storage-sdks.md)
records ZS3 reuse, the tested local patch and remaining adapter requirements.

Use fixed disk chunks with keys derived from their byte offsets. Merge repeated
writes locally, then conditionally replace the chunk's complete contents.
The [chunk design](chunks.md) explains the cost tradeoffs before the protocol.
Chunk geometry is persisted, independent of logical sectors and NBD request
limits. A small write must not rebuild/upload its chunk on the FLUSH path.

Track accepted, locally durable and remotely published state separately. The
journal is the durable backlog; never keep an in-memory upload queue. Fixed
workers own bounded, disk-prepared replacements for distinct chunks. Each job
fixes the exact outgoing bytes, checksum, captured sequence and expected provider
version before mutation. Reconcile ambiguous outcomes before preparing a newer
replacement of the same chunk. Do not treat LIST ordering as a commit protocol
or assume multi-object transactions.

Publish recovery metadata before reclaiming covered journal bytes. An old upload
must never clear a newer overwrite. Bound RAM, active prepared copies, catalog
space and dirty journal bytes independently; apply backpressure when these budgets
are exhausted. Readers must remain coherent while stable object keys change.
Cold reads may need to wait for publication; local reads and FLUSH must progress.

## Write backpressure

Use space-based admission control. Before accepting a write, reserve journal
capacity for its payload, framing and persistence metadata. Account for occupied
space plus reservations for in-flight writes, including repeated overwrites of
the same blocks. Distinct dirty block bytes alone undercount journal usage.
Release capacity only when journal space is safely reclaimed after remote
publication, not merely when an upload request completes.

Start with a hard byte budget and high/low watermarks: pause write admission at
the high watermark and resume below the low one. A write must fit its reservation
without exceeding the budget. Keep headroom outside that budget for flush and
recovery metadata and any compaction needed to reclaim space. Clean cached data
is evictable; never evict the only durable dirty copy to admit more writes.

Reserve persistence costs at admission so FLUSH can complete for already accepted
writes without waiting for uploads. Bound waiting requests and their buffered
payloads too; blocking admission must not create an unbounded RAM queue. Request
handling must allow eligible reads, flushes, uploads and reclamation to progress
while new writes wait, preserving block-device ordering. Verify this explicitly
when designing the NBD request loop.

A full bounded input queue eventually stops the socket reader, so later requests
on that same byte stream can wait behind write payloads. Separate admission
prevents worker starvation, but does not guarantee progress past an unlimited
client pipeline. Size pending-request capacity for the supported client queue
depth and verify saturation with the kernel client. Do not promise unconditional
read/flush progress when the input queue itself is full.

During a prolonged object-storage outage, cached reads may continue, cold reads
may fail and writes eventually stall. With Ceph, stalls can affect client latency
and OSD health. Local flush durability does not remove the sustained upload
throughput requirement. Add gradual throttling below the hard limit only if
measurements justify it; watermark values remain to be chosen.

Fault tests must stop uploads while writes continue, verify bounded disk and RAM
usage and successful local flushes of accepted writes, then restore uploads and
verify admission resumes after safe reclamation. Include repeated overwrites and
restart while admission is paused; preserve seeds, byte models and failed fixtures.

## Preventing stale attachment after cache loss

The remote disk image may lag locally flushed writes. Returning that older image
under the same OSD identity would violate disk persistence semantics and could
confuse Ceph's own logs. Ordinary Ceph peering must not be assumed to fix this.

A required design element is a persistent remote dirty-epoch/cache-identity
marker. Establish it before acknowledging local durable writes that are absent
remotely. This can be amortized over a write-back session; it does not require
one object request per flush. Preserve the marker through remote head updates.

If the expected local cache/journal is absent while that marker indicates a
potential dirty tail, refuse attachment as a healthy current disk. Require an
explicit failed-OSD replacement/rebuild workflow. Do not automatically roll back
an OSD to a previous remote checkpoint. If ownership/marker state is uncertain,
fail closed.

Clear the marker only after proving all relevant writes are remotely committed,
with no concurrent local writes able to invalidate that proof. A quiesced drain
and clean detach can establish this. A remote checkpoint/drain operation is
separate from ordinary NBD FLUSH. Same-host session claim/restart is now
implemented with a persisted owner bound to the machine, cache path and journal;
see [the exact protocol and assumptions](persistence.md#identity-and-ownership).
Distributed takeover, real-provider validation and clean release remain unfinished.

## Failure expectations

| Failure | Behaviour |
| --- | --- |
| Process crash, disk retained | Validate ownership; replay local journal; resume. |
| Machine restart, disk retained | Same recovery; no compulsory Ceph backfill. |
| Dirty local disk permanently lost | Fail attachment; replace/rebuild OSD through Ceph. |
| Clean detach, all data remote | Permit cold attachment after checking identity and ownership. |
| Object storage unavailable | Hot reads may work; cold reads can fail; dirty space eventually backpressures writes. |
| Corrupt committed local journal | Fail recovery rather than discard acknowledged records. |
| Upload/publication/GC interrupted | Retain a recoverable local or published remote representation. |
| Concurrent/stale writer | Fence it before serving a new owner; no automatic split-brain recovery. |

Ceph protects application data only within its actual replica/EC placement and
failure assumptions. Ceto does not add protection against losing every dirty
Ceph replica before upload. Object-storage checkpoints are not automatically a
consistent cluster-wide disaster-recovery backup.

## Performance and costs

BlueStore commits continuously as transactions arrive, batching its current
queue. Direct data writes may need a data barrier then a RocksDB WAL barrier;
BlueFS metadata can add barriers. Deferred writes journal payloads before final
placement. A normal OSD commit needs durability even without an occasional
application-level fsync. No production flush-rate measurement exists yet.

Local flush semantics keep object-store round trips off those barriers. They
allow uploads to batch over a longer interval, making the local write-back tier
useful. Sustained writes still have to fit the upload/compaction budget.

Retain Ceph replication. A size-3 replicated pool keeps about three remote
payload copies before compression and metadata/log overhead. EC differs and
needs its own tests. Capacity savings require fewer/smaller instances; unused
bundled instance SSD capacity alone does not reduce a bill. Cache admission
should distinguish hot demand reads from scrub/recovery/backfill scans.

Measure bytes and requests per application write, dirty lag/space, cache hit
rate, cold-read and committed-write latency, remote garbage, checkpoint time,
restart time and instance capacity saved. Separate logical from physical bytes.

## Milestones

1. Baseline: three real BlueStore OSDs on sparse files; RBD snapshots, clones,
   seeded stress and restart verification; S3 and Azure primitive probes.
2. Volume/cache identity, writer fencing, dirty marker and versioned local
   journal framing. Crash, torn-tail and corruption regression tests.
3. Userspace NBD, coherent range overlay and locally durable FLUSH; userspace
   client correctness before mapping a host kernel device.
4. Provider-neutral upload, remote recovery, bounded reclamation and backpressure.
5. Real BlueStore over NBD; stress, scrub and recovery traffic; local-cache-loss
   tests proving safe failed-disk behaviour rather than silent rollback.
6. PostgreSQL on RBD: compare direct Ceph backing with Ceto-backed OSDs, using
   the same durability settings and active datasets both within and beyond cache.
   See [the database comparison requirements](stress-testing.md#database-performance-comparison-to-add).

## References

Ceph source was inspected at commit `796fdc4ceb1`. Useful entry points:
`BlueStore::_kv_sync_thread`,
`_txc_committed_kv`, `BlueRocksEnv` Sync, `BlueFS::_fsync`, KernelDevice flush and
`BlockDevice::is_valid_io`.

- [NBD protocol](https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md)
- [BlueStore write strategies](https://docs.ceph.com/en/latest/dev/bluestore/)
- [SBCL manual](https://www.sbcl.org/manual/)
- [Drakma HTTP client](https://edicl.github.io/drakma/)
- [Ironclad cryptographic library](https://github.com/sharplispers/ironclad)
- [Common Lisp NBD library](https://gitlab.com/ralt/nbd)
- [S3 consistency](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Welcome.html#ConsistencyModel)
- [S3 conditional writes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html)
- [Azure concurrency](https://learn.microsoft.com/en-us/azure/storage/blobs/concurrency-manage)
