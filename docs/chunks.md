---
---
# Offset-based chunks and uploads

## Why this layout

Each object holds a fixed region of the disk, named by its starting offset.
Ceto overwrites local cached sectors in place and uploads their current contents,
so repeated writes do not create an accumulating history to compact or replay.

A small update can still require replacing a whole remote chunk. The uploader
fetches missing portions, combines them with local sectors and conditionally
replaces the object. Larger chunks reduce request counts; smaller chunks reduce
extra transfer. The local 64 KiB cache slots and logical sector size are separate
choices from the remote chunk size, currently configurable from 4 KiB to 1 MiB.

The payload remains opaque. Ceph keeps BlueStore, RBD, snapshots, clones and
replication; Ceto supplies its block devices from outside the Ceph source tree.

## Local durability and bounded work

A successful flush syncs local mapping metadata and payloads on the same cache
device. Remote publication is asynchronous. All writes stay local, including
partial updates to an uncached region. They need no object-store round trip.

Unflushed writes may survive a restart, as on a normal disk. A bounded worker can
also persist a prepared snapshot containing them before the next explicit flush.
Only active jobs have prepared copies. The backlog lives in cache-slot metadata
and the publication catalog, not an in-memory upload queue.

Workers select different remote offsets. Their concurrency independently bounds
active object buffers and prepared disk snapshots. A retry reopens the same job. Fresh jobs use the provider's conditional PUT
directly; existing prepared jobs first reconcile any lost response by reading
and verifying the current object. This avoids an extra full-object GET on each
normal replacement without changing recovery.
A remote outage leaves dirty slots pinned; admission eventually waits rather
than overwriting unpublished bytes or allocating an unbounded queue.

An optional `:coalesce-delay` on `start-uploader` lets low-pressure writes combine
for a fixed window of zero to one second (default zero). It retains no payloads
or work queue in RAM. Repeated writes do not extend the deadline. Prepared retries
skip the window; reaching a quarter of the dirty slot, byte or sector budget
also bypasses it. The tradeoff is more remote lag in exchange for potentially
fewer replacements. Local FLUSH remains immediately serviceable and durable.

## Publication order

1. Check that the remote dirty head still belongs to this cache and owner.
2. Select a dirty remote offset that has no active prepared job.
3. Read any required remote bytes outside foreground write locks. Copy a bounded
   local snapshot under the cache mutex, then encode and hash it outside that lock.
4. Persist the prepared snapshot and its expected provider version in a fixed
   worker slot. Reserve catalog capacity before changing the remote object.
5. Conditionally replace the offset object. If a response was lost, compare the
   existing object's digest with the prepared body before retrying.
6. Durably replace the local catalog with the confirmed version and digest.
7. Mark covered local sectors clean only if their sequences are no newer than
   the snapshot. Keep newer writes dirty, remove the prepared job durably and
   wake admission waiters.

Publication syncs and network IO do not hold foreground write locks. The bounded
local copy and mapping checks still need synchronization. Clean data can remain
in its cache slot until LFU eviction; there is no prefix to punch out or log to
compact.

## Recovery and integrity

The private publication catalog is required state. Its sorted, checksummed
records identify allocated remote regions, sequences, digests and provider
versions. Missing or corrupt required metadata fails attachment. An allocated
object that is absent, changed or malformed fails a read; it never becomes a hole.

After restart, Ceto checks the device and owner identities and streams slot
metadata. It discards clean copies and gives dirty sectors a fresh sequence above
both the catalog and prepared jobs. An older prepared snapshot can then finish
without cleaning newer recovered bytes. See [local persistence](persistence.md).

Provider downloads validate their expected version, SHA-256, CRC and identity.
Steady-state local reads use the requested bytes directly; application-data
integrity belongs to the consumer, primarily BlueStore. Ceto validates its own
mapping metadata before mutations and upload snapshots.

A conservative gate excludes remote reads while transfers may replace objects.
Readers get a turn before another transfer group starts. Local covered reads,
writes and flushes continue during slow network operations. This preserves a
coherent read view, but a miss can queue reads behind remote work.

## Metadata and memory

The publication catalog is streamed on disk, with a separately bounded RAM cache
for selected records. Lookup and replacement still have linear costs on misses;
a more efficient disk index is needed before scaling allocation counts far beyond
the local lab. No logical-volume-sized map is retained in RAM.

Slot mappings, dirty-sector admission, read buffers, pending block requests,
provider transfers and prepared jobs have independent bounds. See
[cache policy](clean-cache.md), [catalog caching](catalog-cache.md) and
[validation evidence](../notes/validation-evidence.md).
