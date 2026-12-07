---
---
# Architecture

Ceto exposes object-backed Linux disks through NBD. A local SSD block device
holds active data and incoming writes; object storage supplies bulk capacity.
Applications keep their existing storage stack.

```text
Block-device consumer -> Linux NBD -> Ceto
                                      |-> local SSD: cached sectors + mappings
                                      |-> object storage: fixed disk chunks
```

## Local-disk durability

**Writes stay local. A flush syncs the SSD. Uploads happen in the background.**

Incoming writes update cached sectors in place. Their mapping metadata lives on
the same device, so one device flush makes both durable. Repeated overwrites do
not create a growing write history. Writes to uncached regions also stay local;
the uploader fetches any missing bytes when it assembles a remote chunk.

The SSD remains essential until publication finishes. Losing a dirty cache must
fail attachment rather than silently restore an older remote image. Redundancy
and recovery from a failed disk belong to the consumer. With Ceph, replication
provides the surviving copies needed to rebuild the OSD.

| Event | Behaviour |
| --- | --- |
| Restart with the original device and metadata intact | Recover slot mappings and resume; flushed writes survive if the device honours persistence |
| Lose a dirty cache | Refuse attachment; the consumer must rebuild the disk |
| Unflushed write at a crash | Some or all of it may survive, as on a normal disk |
| Clean detach and attachment elsewhere | Unfinished; ownership checks remain required |

## Cache slots and capacity

The local device has a fixed number of 64 KiB payload slots. A small on-device
mapping table identifies their logical offsets and present sectors. Missing
local sectors are read from object storage; only known remote holes become
zeros. There is no payload journal or commit log.

Clean slots use aging LFU with probation. Frequently accessed regions resist
one-off scans, and old heat gradually decays. Dirty slots cannot be evicted.
Once their bytes are published safely, they can remain cached or be reused.

The slot size trades mapping overhead for granularity: a scattered small write
can reserve a whole slot. Logical sector size remains independent. Dirty space,
slot metadata, concurrent reads, active uploads and NBD requests all have their
own limits. RAM never retains the SSD's payload set.

When dirty limits are reached, write admission waits for publication or an
explicit limit increase. Reads and flushes must remain available. Background
network operations, hashing and publication syncs run outside foreground write
locks; copying a bounded local snapshot still needs synchronization.

## Remote chunks and uploads

Each object represents a fixed disk region, named by its starting offset. The
bounded uploader combines current local sectors with any required remote bytes,
then conditionally replaces that object. The catalog becomes durable before
covered sectors become clean. Newer writes remain dirty.

The tradeoff is replacing a whole object after small changes. Larger chunks
reduce request counts; smaller chunks reduce extra transfer. Chunk size needs
workload measurements, rather than a presumed relationship to Ceph's sector size.

Only active jobs have prepared disk snapshots. Pending work comes from durable
slot mappings and the publication catalog, not an in-memory upload queue. The
private metadata directory holds ownership records and that catalog; recovery
needs both it and the original cache device.

## Integrity and ownership

Ceph BlueStore is the primary target for performance and integrity decisions.
It already checks application data, so Ceto's steady-state local reads use the
requested sectors directly. Ceto validates its own mapping and ownership metadata
and verifies downloaded objects. Other consumers need their own application-data
integrity checks.

After restart, disposable clean copies are invalidated. Recovered dirty sectors
receive a fresh sequence above existing upload snapshots, preventing an old job
from cleaning newer in-place bytes. Corrupt required metadata fails attachment.
See [the persistence details](persistence.md) and [cache policy](clean-cache.md).

Before writable attachment, Ceto conditionally establishes a remote dirty marker
bound to the cache and owner. Local locks cover both the device and metadata
directory. Ownership also checks the Linux machine identity and original paths.
These are same-host recovery rules, not distributed fencing or protection against
cloned devices and hosts.

## Implementation and validation

The native service runs on SBCL, with provider-neutral adapters for Amazon S3,
Azure Blob Storage and Google Cloud Storage. An opt-in loopback Swank listener
supports live inspection, profiling and operational changes. Bounded counters
track local state and provider requests; cost estimates require explicit rates
and inventory inputs.

The [validation record](validation.md) distinguishes local correctness tests,
process crashes and the real kernel NBD/Ceph/PostgreSQL lab. Power-loss behaviour,
live-cloud performance, distributed takeover and production deployment remain
unverified or unfinished.

[Protocol details](design-notes.md) · [Upload protocol](chunks.md) ·
[Operations](operations.md) · [Alternatives](alternatives.md)
