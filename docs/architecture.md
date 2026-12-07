---
---
# Architecture

## Purpose

Ceto is a general-purpose object-storage-backed block volume with a local SSD
write-back tier. Size SSDs for hot data and pending uploads; keep bulk capacity
in object storage. A Common Lisp service on SBCL will expose NBD volumes with
provider-neutral adapters for Amazon S3, Azure Blob Storage and Google Cloud
Storage (GCS).

```text
Block-device consumer -> Linux NBD -> Ceto
                                      |-> local SSD: hot blocks + journal
                                      |-> object storage: bulk disk data
```

Ceph BlueStore is the first consumer. Supplying its disks from outside Ceph
preserves unmodified RBD, snapshots, clones and replication. Disk contents stay
opaque to Ceto.

## The main tradeoff: local-disk durability

**Flushes save data to the local SSD. Uploads happen in the background.**

Ceto confirms a flush once the writes are safely stored on the SSD and can be
recovered after a restart. It combines pending changes before uploading them
to object storage.

Reads use the newest data, taking it from the local SSD when available and
fetching the rest from object storage. See [how uploads are organized](chunks.md#why-this-layout).

This keeps object-storage round trips off the normal flush path. In exchange,
the SSD holds essential data until upload completes. It cannot be discarded
while dirty.

| Event | Required behaviour |
| --- | --- |
| Restart with local disk intact | Replay the journal and resume; successful flushes survive if the disk honours persistence |
| Lose a dirty local disk | Fail attachment; unuploaded writes are lost from that volume |
| Clean detach after complete upload | Allow attachment elsewhere after identity and ownership checks |

Ceto provides no independent protection against local disk loss. With Ceph,
replicas and recovery supply that protection, within Ceph's placement and failure
limits. Other consumers need their own redundancy or must accept that risk.

Synchronous remote commits would add object-storage latency to flushes.
Replicating Ceto journals would add another distributed storage protocol.
We choose local-disk durability and accept recovery by the consumer after disk loss.

## Never silently restore a stale disk

Ceph BlueStore is the primary target for performance and integrity decisions.
It already checks application data, so trusted clean-cache hits rely on those
consumer checks instead of rehashing a whole chunk for every small read. Ceto
checks its own recovery metadata and verifies remote downloads and upload merges.
Other consumers need to provide their own application-data integrity checks.
See [the clean-cache integrity model](clean-cache.md#integrity-restart-and-bounds).

The remote image can lag behind successful flushes. Reattaching it after losing
a dirty SSD would silently roll the volume back.

Before acknowledging writes durable only locally, establish a persistent remote
dirty marker tied to the volume and cache identity. This is a prerequisite for
a write-back session, not a remote request per flush. Missing required local state
must fail attachment; Ceph then needs an explicit OSD replacement/rebuild.

Each volume needs one fenced writer. The first library implements a local cache
lock, clean-to-dirty conditional publication and journal recovery. A persisted
owner record permits matching same-host/cache-path restarts. Different hosts,
paths, owners or journals fail attachment; distributed takeover is unsupported.
Missing or corrupt committed bytes must produce errors, never fabricated zeros.
Reclaim journal records only after
publishing their remote payloads and recovery metadata safely.

## Store current disk chunks, not a write history

Each remote object holds a fixed region of the disk, named by its starting
offset. We merge repeated writes locally and upload the resulting chunk in the
background. This avoids paying to upload every intermediate overwrite and avoids
replaying a remote journal to find the current disk contents.

The cost is replacing a whole chunk even for a small update. If the rest of that
chunk is absent locally, Ceto must download it first. Small chunks reduce this
extra traffic; larger chunks reduce request counts. Chunk size needs workload
measurements rather than a presumed relationship to Ceph's sector size.

A fixed worker limit bounds upload concurrency, buffers and prepared disk copies.
Dirty data stays protected until publication is safe; clean cached chunks should
use aging LFU with probation to resist scans. Cache policy never authorizes
throwing away unpublished writes. The optional [clean cache](clean-cache.md)
implements this policy with independent disk and metadata budgets.

See [the chunk design](chunks.md) for readable tradeoffs followed by persistence,
recovery, concurrency and memory details.

## Capacity and operating costs

- RAM has a separate budget. Disk capacity must not imply an equally large RAM
  allocation. Keep payloads on SSD; bound index entries, read buffers, recovery
  memory and pending requests independently of volume and journal capacity.
- Cold reads depend on object-storage latency and availability. Scans such as
  Ceph scrub and backfill can displace useful cached data.
- Uploads must keep up over time. Reserve journal space before accepting writes;
  pause admission at a high watermark and resume below a low watermark. Bound
  waiting requests and reserve headroom so accepted writes can still flush
  locally. Separate admission from request handling; a full input queue can
  still stall later requests on that socket. See [write backpressure](design-notes.md#write-backpressure).
- Keeping Ceph replication also keeps its capacity cost: a size-3 pool stores
  roughly three remote payload copies before compression and metadata/log overhead.
- Savings require fewer or smaller instances. Emptying SSDs bundled with the
  same instances does not itself reduce the bill.

## Service design and status

Use SBCL's live environment to inspect volumes, diagnose blocked work and change
operational policies without restarting. An opt-in loopback Swank listener
connects Emacs to the running process. Bounded per-session and per-store
[counters](operations.md) expose capacity, local durability and request usage.
Cost estimates combine observed attempts with explicit pricing and inventory;
logical volume size does not measure remote storage consumption.

SBCL's native compiler, specialized arrays, type declarations and profiling tools
let measured hot paths be optimized within the same dynamic system. Implement a
limited native NBD server so Ceto owns request scheduling and bounded queues.
The tradeoffs are owning protocol conformance, cloud-provider adapters and SDK
integration, and measuring GC latency under load. Journal formats and durability
rules remain explicit, versioned contracts.

A sparse-file Ceph lab exists. Separate SBCL/NBD and object-storage prototypes
passed [feasibility checks](validation.md#sbcl-service-evaluation). A production
service launcher remains unfinished. A
[persistence library](persistence.md) now
implements identity files, local locking, bounded journal append and flush/replay,
plus a coherent local read overlay with seeded byte-model and process-kill tests.
Remote marker tests use memory, [S3](s3.md) and [Azure/GCS backends](cloud-adapters.md),
including HTTP claim/reconciliation tests against local emulators. Same-host dirty-session recovery is tested separately;
a [native Unix-socket NBD server](nbd.md) connects READ, WRITE and FLUSH to that
session API with bounded queues and separate admission/read workers. Distributed
ownership and clean detach remain unfinished. The [private VM lab](integration.md)
exercises kernel NBD, real Ceph OSDs and PostgreSQL on replicated RBD. The [offset-chunk implementation](chunks.md)
locally merges writes, conditionally replaces chunks, serves remote reads and
reclaims published journal prefixes.
A [bounded RAM metadata cache](catalog-cache.md) avoids repeated full-catalog
lookups while keeping disk authoritative. Existing results do not prove
machine-loss safety.

[Protocol details](design-notes.md) · [Validation evidence](validation.md) ·
[Existing alternatives](alternatives.md) · [Lab](https://github.com/ralt/ceto#readme)
