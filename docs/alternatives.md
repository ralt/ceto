---
---
# Existing object backed block devices

## Decision

None of the three candidates is a drop-in replacement for Ceto's chosen
contract. s3backer and ZeroFS put object storage on the FLUSH path. GlideFS
flushes locally, but its tested release silently served an older remote image
after losing dirty local state and after corruption of a flushed WAL record.

Building Ceto is therefore a choice to own the storage engine in exchange for
the required failure behaviour and SBCL's live operating model. It is not a
claim that a new implementation will be safer or faster. Ceto now has a
[local persistence foundation](persistence.md), including matching same-host dirty
restart; distributed fencing and the object-backed volume service remain unfinished.

Assessment date: 2026-12-04. The s3backer and ZeroFS findings below come from
source and documentation review. GlideFS also received a focused binary test.
No candidate was run beneath BlueStore, and no comparative performance benchmark
or physical machine-loss test was performed.

## Requirements compared

| Requirement | s3backer | GlideFS | ZeroFS |
| --- | --- | --- | --- |
| Expose an object-backed NBD disk | Yes, through nbdkit | Yes; also ublk | Yes, exports files from its own filesystem |
| Local SSD working set smaller than the volume | Block cache, optionally persisted locally | Local write-back files plus clean caches | Local object cache; pending writes are buffered in RAM |
| FLUSH persists locally without waiting for object storage | No: waits for remote block write-back | Yes: syncs local data and WAL | No: uploads segments and flushes remote metadata |
| Restart with the local dirty state intact | Dirty-cache recovery option, tied to mount tokens | Passed the focused retained-cache test | Recovers the remote durable prefix; completed FLUSHes are remote |
| Lost dirty cache must refuse stale attachment | Mount-token conflict blocks an ordinary writable mount; not equivalent to writer fencing | Failed the focused test: attached and returned old data | Different contract: a completed FLUSH is already remote |
| Corruption of committed local records must fail recovery | Not tested; a local-only FLUSH would require changing the cache contract | Failed the focused test: skipped a corrupt WAL record and returned old data | No local dirty journal in this persistence model; not fault-tested here |
| Bounded writes that wait when upload falls behind | Cache/dirty-count limits wait for space; callbacks can occupy nbdkit workers | SSD pressure rejects new-block writes with ENOSPC; not Ceto's admission policy | Bounded segment sealing/upload concurrency; writes can wait for remote progress |
| Native S3 and Azure adapters | S3-compatible APIs; no native Azure Blob adapter in the reviewed tree | Both, through Rust object_store | Both, through its object-storage layer |
| SBCL inspection and live code changes | No | No | No |

The table records the pinned reviews above, not implementations of equal
maturity. Current Ceto uses a native NBD service and a direct block-device cache;
[validation](../notes/validation-evidence.md) describes the tested boundaries. Ceto protects its own
mapping metadata and delegates live payload integrity to BlueStore.

## s3backer

s3backer is the longest-established candidate: its changelog starts in 2008.
It stores disk blocks as individual S3 objects and has a bounded block cache,
optional disk-cache persistence and recovery of dirty blocks after an unclean
shutdown. This is substantial existing machinery, not just an NBD wrapper.
[Changelog](https://github.com/archiecobbs/s3backer/blob/676920c9615b96ae58bfd254efc8644af408199c/CHANGES),
[cache implementation](https://github.com/archiecobbs/s3backer/blob/676920c9615b96ae58bfd254efc8644af408199c/block_cache.c).

The NBD FLUSH callback calls `flush_blocks`. That path wakes upload workers and
waits until the selected dirty blocks become clean. It therefore includes
object-storage progress. `blockCacheSync` makes writes synchronous; it does not
select a local-only durability boundary.
[NBD callback](https://github.com/archiecobbs/s3backer/blob/676920c9615b96ae58bfd254efc8644af408199c/nbdkit.c#L476),
[flush implementation](https://github.com/archiecobbs/s3backer/blob/676920c9615b96ae58bfd254efc8644af408199c/block_cache.c#L522).

Its mount tokens are relevant to Ceto's identity design: startup compares local
and remote tokens, and a missing matching cache does not automatically clear an
unclean remote mount. However, the remote token operation reads and then writes
the token; that is not an atomic ownership claim that fences a racing writer.
Changing FLUSH to sync only the disk cache would require a fresh audit of
recovery ordering, cache I/O error handling and ownership, plus an Azure adapter.
[Startup checks](https://github.com/archiecobbs/s3backer/blob/676920c9615b96ae58bfd254efc8644af408199c/s3b_config.c#L2019),
[token operation](https://github.com/archiecobbs/s3backer/blob/676920c9615b96ae58bfd254efc8644af408199c/http_io.c#L1244).

**Fit:** a reasonable existing option if remote flush latency is acceptable.
Adapting it to Ceto's contract would be storage-engine work, not configuration.

## GlideFS

GlideFS is the closest architectural match. NBD FLUSH syncs the local data file
and WAL; uploads publish packed blocks and manifests later. Its generation and
lease-revision tokens, conditional manifest publication, recovery tests and
handoff machinery show that it addresses real ownership and lifecycle problems.
The review does not establish that its fencing prevents every stale local
acknowledgement during a partition.
[Local flush](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/src/block/write_cache/flush.rs#L294),
[generation fence](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/src/block/fence.rs).

### Reproduced recovery mismatches

The test used the Linux amd64 asset from release `v0.9.42`, which reports
`glidefs 1.0.1`. Its SHA256 matched the release metadata:
`816390c8f6b2e13a4311ec15c925dc9bc38a1aa0cab1160f94a8ed7ef88c57c7`.
The release tag resolves to `34f23e2c9dd1d3cf6061d1c768f2e4188a963450`.

The server ran against a dedicated Moto bucket in disposable containers with
all capabilities dropped and no host block devices. A libnbd client used a
4 KiB block at offset zero. Automatic upload was disabled with
`flush_threshold = 0` to keep the dirty window deterministic.

1. Write A, issue NBD FLUSH, then explicitly drain A to object storage.
2. Overwrite with B, issue NBD FLUSH and verify that reads return B.
3. Kill the server without a graceful drain. Preserve its cache files.
4. Restart with those files: attachment succeeds and returns B, as required.
5. In a separate restart from the preserved crash state, change one CRC byte
   in the complete 20-byte WAL record. Attachment succeeds and returns A.
6. In another restart, retain the remote objects but use an empty local cache.
   Attachment succeeds and returns A.

Steps 5 and 6 violate Ceto's requirement to fail attachment or recovery instead
of presenting stale data. They establish behaviour in this configuration and
release, not a result for every release or deployment. The reviewed later source
also returns an empty replay for a missing WAL, skips bad-CRC records, and can
open a fresh cache against an existing remote manifest.
[WAL replay](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/src/block/wal.rs#L368),
[cache creation](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/src/block/write_cache/init.rs#L26),
[manifest recovery](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/src/block/router.rs#L2001).

Its pressure policy also differs: above 95% SSD utilization, writes that need
new local blocks return ENOSPC while overwrites of present blocks may continue.
That bounds growth differently from pinning dirty local slots and waiting for
safe reclamation.
[Write admission](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/src/block/handler.rs#L1125),
[pressure tests](https://github.com/beyondoss/glidefs/blob/00b229809527db2de5f7f8b9821a6945b575bed4/glidefs/tests/integration/ssd_pressure.rs).

**Fit:** useful design reference and possible fork candidate. Adoption requires
fixing dirty-cache identity and corruption handling, validating fencing, and
choosing a different pressure policy. It would also mean accepting Rust as the
engine rather than gaining SBCL's live environment.

## ZeroFS

ZeroFS exposes NBD devices through files in its own object-backed filesystem.
File data is packed into immutable segments and metadata lives in an LSM tree.
Its NBD handler routes FLUSH to a coordinator that uploads the open segment and
flushes the metadata. This gives a stronger per-volume remote durability
boundary, with object-storage work on the barrier path.
[NBD semantics](https://github.com/Barre/ZeroFS/blob/367d0736ae9477e72a4e4f95137dd0b028ddbc3a/documentation/src/app/nbd-devices/page.mdx),
[flush coordinator](https://github.com/Barre/ZeroFS/blob/367d0736ae9477e72a4e4f95137dd0b028ddbc3a/zerofs/src/fs/flush_coordinator.rs#L75).

Setting `ignore_fsync = true` is not a local-disk mode: it makes the barrier a
no-op. Pending data can still be in the in-memory segment, so this cannot
substitute for Ceto's durable local cache. Optional leader/standby replication
adds another storage replication protocol, which is outside the chosen design.
[Client barrier](https://github.com/Barre/ZeroFS/blob/367d0736ae9477e72a4e4f95137dd0b028ddbc3a/zerofs/src/fs/boot.rs#L294),
[buffering and durability](https://github.com/Barre/ZeroFS/blob/367d0736ae9477e72a4e4f95137dd0b028ddbc3a/documentation/src/app/durability/page.mdx).

**Fit:** the strongest candidate to trial if remote flush durability and a
broader filesystem engine are acceptable. A local-durability mode would change
its persistence architecture substantially.

## Maintenance and adoption risk

| Project | Public signals on the assessment date | Implication |
| --- | --- | --- |
| s3backer | History since 2008; latest changelog release 2.1.6; about 625 GitHub stars | Longest history, but that does not prove a large BlueStore deployment population |
| GlideFS | Repository created in 2026; frequent 0.9 releases; about 10 stars | Active development with a small public footprint; extensive test sources do not override the reproduced failures |
| ZeroFS | Repository created in 2025; published 2.3 releases; about 3,200 stars | More public attention and a broad CI configuration, including Jepsen and filesystem suites; not proof of BlueStore suitability |
| Ceto | Baseline lab and feasibility prototypes only | All production engineering, compatibility and maintenance responsibility remains ahead |

Upstream test sources and workflows were inspected, not independently rerun.
No reliable installed-user count or production BlueStore reference was
established. Star counts measure attention, not adoption. Sources:
[s3backer](https://github.com/archiecobbs/s3backer),
[GlideFS](https://github.com/beyondoss/glidefs),
[ZeroFS CI](https://github.com/Barre/ZeroFS/blob/367d0736ae9477e72a4e4f95137dd0b028ddbc3a/.github/workflows/ci.yml).

s3backer's source is GPL-2.0-or-later with an OpenSSL exception; GlideFS is
AGPL-3.0; ZeroFS offers AGPL-3.0 and commercial licensing.

## Recommendation for Ceto

Keep the current local-disk durability contract. Neither disabling barriers nor
accepting stale attachment is an acceptable shortcut to local latency.

Proceed with a native SBCL engine if live inspection, dynamic changes and its
optimization tools justify owning that engine. Use GlideFS as a design reference,
but turn the two reproduced recovery failures into acceptance tests for Ceto
before optimizing throughput. Add partitioned-writer, full-cache and
crash-during-reclamation tests before BlueStore integration.

If the priority shifts to using an existing implementation quickly, revisit
ZeroFS with remote-flush latency measurements, or a GlideFS fork with the
identified contract gaps fixed. There is no measured performance comparison here
that establishes building Ceto as the fastest route.

## Retained evidence

Pinned source snapshots, the test harness, release provenance, reports, logs,
remote-object copies and local cache fixtures are retained under ignored local
`artifacts/comparison/glidefs-20261204/`. Completed runtime run:
`abec20626e26447ab2cb50c25b8b3388`. Earlier harness failures are retained too.
Only containers and the network created by the harness were removed; no existing
lab volume or host block device was used.
