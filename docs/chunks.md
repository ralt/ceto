---
---
# Offset-based chunks

## Why this layout

Each object holds one fixed region of the disk. Its key comes from that region's
starting offset: updating that region replaces the same object. Ceto merges
pending writes locally before uploading, so ten overwrites of a sector can become
one upload of its final contents. The local journal remains the durable record
until publication is confirmed.

This keeps the remote disk understandable: find the chunk for an offset and read
it. There is no remote history of journal segments to replay or compact. Ceph
continues to provide replication, snapshots and clones above Ceto.

The main tradeoffs are:

| Choice | Benefit | Cost |
| --- | --- | --- |
| Replace fixed chunks | Simple addressing; current data is directly readable | A small change still uploads the whole chunk |
| Merge writes locally | Repeated overwrites share one upload | Uses local disk space and background CPU; batching adds remote lag |
| Smaller chunks | Less extra data transferred for isolated updates | More objects and requests |
| Larger chunks | Fewer requests for adjacent updates | More bytes transferred for small cold reads and partial writes |
| Bounded parallel uploads | Hides some network latency | More active buffers, requests and reserved SSD workspace |
| Keep dirty data until publication is safe | Preserves acknowledged writes through process crashes | An outage eventually fills the dirty budget and pauses new writes |

The reader downloads and verifies a whole chunk on a clean-cache miss, even for
a small read. The [clean SSD cache](clean-cache.md) spreads that cost over repeated
accesses without retaining payloads in the Lisp heap. If bucket versioning retains overwritten
objects, those old versions also consume storage despite the stable keys.

Rebuilding a disk from current chunk objects should require less work than
replaying an accumulated remote write history. Restarting with the SSD intact
also gets less work once published journal records have been reclaimed. These
are design expectations, not measured recovery speedups. Losing a dirty cache
still fails attachment, even when some chunks have reached object storage.

A clean on-disk read cache should use aging LFU with a probation period: retain
frequently used chunks, let old popularity fade, and avoid giving a one-off scan
the entire cache. Only clean data is evictable. Dirty data is protected by
publication state, not frequency. The optional [clean SSD cache](clean-cache.md) implements this policy and reloads
valid cached bytes after restart.

## Current implementation

The main `ceto` system loads the offset-chunk uploader and backing reader. The
journal-segment uploader and its formats have been removed; kinds 7/8/9 stay
reserved rather than being assigned new meanings. Existing local identity,
owner, journal-write and flush formats keep their meanings.

```lisp
(defparameter *uploader*
  (ceto:start-uploader *session*
                       :chunk-size (* 256 1024)
                       :concurrency 2))
(ceto:uploader-state *uploader*)
(ceto:stop-uploader *uploader*)
```

Chunk size is persisted and cannot change on reattachment. It is a power of two
from 4 KiB to 1 MiB and cannot be smaller than the logical sector. The final chunk
may be shorter. Concurrency is 1 through 16; the default is two. A manual controller
uses `:background nil` and `(ceto:upload-next-chunk *uploader*)`. Separate manual
steppers may use distinct slot numbers below the configured concurrency.

One fixed worker owns each active slot. Pending work comes from the durable
journal, not a RAM queue. At most one prepared replacement per slot is stored on
SSD, and the same chunk cannot occupy two slots. A partial replacement fetches
the previous chunk, applies committed writes through a captured local durability
boundary, and saves the exact new object before attempting publication. Accepted
but unflushed writes remain local.

## Replacement and recovery protocol

1. Check the dirty owner. Find an unpublished durable sector through the bounded
   journal-reference overlay, excluding chunks already claimed by another slot.
2. Read its prior contents, if allocated, and merge durable journal updates.
   Preserve untouched sectors; only explicitly unallocated ranges are zeros.
3. Persist `chunk-pending-N`: the offset, captured sequence, digest, expected
   provider version and exact outgoing object. Sync before any remote mutation.
4. Conditionally replace `volumes/<volume>/chunks/<hex-byte-offset>`, or create
   it if unallocated. A provider version is a comparison token, not a checksum.
5. For a lost response, read the current object. Its matching digest/identity
   confirms success; the old expected version permits retrying the same bytes;
   any other version fails. Never silently overwrite conflicting data.
6. Atomically replace the local chunk catalog, then unlink the prepared job and
   sync the directory. A newer overwrite remains dirty regardless of the older
   replacement's success.
7. When every record through a captured durable boundary is covered, persist
   that coverage and the reclaimed frontier before punching out the journal's
   old payload prefix. Drop only overlay references at or below that boundary.
   Newer writes and unflushed data survive.

The journal keeps increasing logical positions and sequence numbers, while its
reclaimed prefix becomes sparse. Admission accounts for the live suffix, not the
logical file length. Hole punching requires a supporting Linux local filesystem;
errors stop progress rather than pretending the space was released. Filesystem
block rounding and metadata require additional headroom. This is prefix
reclamation, not journal rotation: eventual filesystem file-size limits remain.

Local readers pin journal references during I/O. Reclamation skips pinned reads
and is retriggered when they finish. Space release wakes attached NBD admission
workers. FLUSH still persists locally and never waits for a provider request.

## Bounds and remaining tradeoffs

The overlay keeps the newest accepted reference and, when needed, one older
flushed reference per indexed sector. FLUSH advances the durable references;
publication marks covered versions without releasing newer writes. These are
rebuildable journal indexes, not a work queue or payload cache. Recovery streams
the retained journal once and reconciles publication flags from the disk catalog.

Each worker captures only the references for one bounded chunk and reads each
selected checksummed record once. Preparing another chunk does not rescan the
journal payload prefix. Fully superseded historical records do not need to be
uploaded. No disk formats change. FLUSH and work selection still scan the bounded
metadata overlay, so very large index budgets have a CPU cost. Payload fields use
lisp-binary custom fields with bounded array copies, avoiding the generic
in-memory stream byte loops. Fixed headers stay declarative, and allocation
bounds and version-1 bytes remain unchanged.

Each worker has one bounded chunk plus one bounded journal frame and codec/
transport scratch allocations. The durable prepared copies reserve up to sixteen
chunk objects independently of journal capacity. No payload history or pending
work list lives in RAM. Stop joins workers before releasing the journal/cache.

The first catalog is a sorted, checksummed disk file, streamed on lookup and
copied through a bounded buffer on replacement. Its independent 16 MiB limit
reserves room for the largest supported version token for each active job before
uploading; exhaustion rejects preparation. This keeps RAM bounded
without introducing a new database dependency, but lookup and publication cost
increase with allocated chunk count. A paged index will be needed before scaling
volume occupancy; this implementation is for correctness validation.

Whole-object reads verify the catalog's provider version, SHA-256, CRC and
identity before returning bytes. Trusted clean-cache hits read only the requested
range, relying on the consumer's payload checks; retained copies verify once on
first access after restart. Upload merges always perform full verification.
See [clean-cache integrity](clean-cache.md#integrity-restart-and-bounds). Missing, changed or malformed allocated objects
fail reads. Remote reads wait for active transfers and fail if interrupted jobs
still need reconciliation; local covered reads, writes and FLUSH continue during
slow uploads. This conservative publication gate preserves coherent reads across
mutable objects, at the cost of cold-read latency. A waiting remote read prevents the next group
of transfers from starting, so continuous uploads cannot starve it. A cold read
can still queue other reads behind it. Parallel PUTs to distinct chunks still proceed concurrently.

The catalog is local recovery metadata and must survive with the private cache.
It is not a remotely published allocation map. Clean detach, recovery onto a new
cache, distributed fencing, journal rotation and
production throughput/RSS validation remain unfinished. Bucket version retention
and its costs are provider/operator policy; stable keys do not disable it.

## Binary records

All new records use the existing version-1 little-endian CETO envelope and CRC32.
New kinds do not change the local journal's existing records:

| Kind | Contents |
| --- | --- |
| 10 | Reclaimed frontier: volume/cache/journal IDs, covered sequence and journal byte end; existing frontier layout |
| 11 | Catalog entry: chunk offset, captured sequence, SHA-256, token type/length and up to 512 token bytes |
| 12 | Catalog header: volume/cache/journal/owner IDs, chunk size, entry count and globally covered sequence; 104 bytes including framing |
| 13 | Prepared entry: same fields as kind 11, with the expected prior token (or absent); followed by the exact kind-14 object |
| 14 | Chunk object: volume and owner IDs, offset, captured sequence, payload length and payload; 72 bytes of framing |

Catalog entries are strictly ordered by offset. Lengths are checked before
allocation, each record is checksummed, and truncated/trailing data fails. Catalog
replacement uses one bounded `chunks-next` file; each upload slot has one bounded
`chunk-next-N` scratch file in addition to its durable `chunk-pending-N` job.
An interrupted temporary payload cannot accumulate a new filename on every retry.
