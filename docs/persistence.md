---
---
# Direct local block cache

Ceto behaves as a local block device backed by object storage. Incoming writes
update local cached sectors in place. A flush syncs the cache device; there is no
payload journal, commit log or per-flush recovery-frontier replacement.

Ceph BlueStore is the primary consumer. It handles application transaction
recovery and checks application data. Ceto preserves local flush durability and
protects its own mapping, ownership and upload metadata. Unflushed writes may
survive a restart, as on a normal disk.

## Volatile write cache and FLUSH

Ordinary WRITE completion can leave mapping updates in a bounded decoded-record
cache. Repeated dirty overwrites share a metadata epoch until an uploader takes a
snapshot; the next covered write advances that epoch so an older upload cannot
clean it. No acknowledged FLUSH depends on this RAM surviving.

FLUSH writes pending maps, captures its frontier and syncs the local device.
The sync runs under a separate lifecycle mutex while later writes can proceed.
Completion does not claim those later writes are durable and does not clear their
changed state. Close waits for in-flight syncs before releasing the device.

The mapping cache defaults to 128 records and is capped at 512, independently of
SSD capacity. Zero disables it. CRC checks happen on mapping load and restart;
cached records remain trusted until reloaded. Corrupt required records fail
recovery. Early writeback or unflushed data may survive, as with a normal disk.


## Data layout and bounds

The cache uses a fixed-capacity SSD block device. Sparse regular files provide
that same byte-addressed device interface in tests; the production layout does
not depend on filesystem holes.

An immutable device header identifies the volume, cache and geometry. A bounded
slot table maps logical volume regions to physical cache slots. Each slot holds
64 KiB of payload and a checksummed mapping record, including per-sector write
sequences. Zero sequence means absent locally, not zero data. Cache metadata and
payload writes reach the same device, so FLUSH syncs both with one device flush.

The slot count has an explicit independent RAM limit. RAM retains bounded slot
and presence metadata, never cached payloads. Recovery streams slot records and
checks their identities and bounds before serving data. Logical volume size does
not determine either SSD allocation or RAM usage.

Writes to uncached regions stay local. They do not download remote chunks.
Reads combine present local sectors with the current remote image; only a known
unallocated remote range is a hole. Invalid required metadata fails attachment.
Clean slots use aging LFU and may be reused; slots containing unpublished sectors
cannot be evicted. Repeated writes overwrite their existing local sectors.

The private metadata directory retains ownership and the remote publication
catalog. Those asynchronous metadata changes keep their durable replacement
rules. Recovery needs both the original device and its metadata directory.

## Uploads and reclamation

The existing bounded uploader builds a fixed offset-based remote chunk from
remote bytes and the latest local sectors. It copies a bounded local snapshot
before encoding, hashing and network operations. Prepared copies remain bounded
by worker count; pending work is derived from persistent local mapping records.

Remote replacement and local catalog publication must finish durably before any
covered local sectors become clean. Newer writes remain dirty. Published data
can remain cached, and clean slots can be reused without hole punching or journal
compaction. Publication metadata IO must not hold foreground write locks.
Backpressure at the configured dirty limits or when every slot is dirty remains
intentional.

## Format transition

This replaces the prototype's journal format outright. Ceto has no deployed
users; no migration or compatibility implementation is provided. Validation uses
fresh caches. Historical test fixtures remain evidence for their recorded source
revisions, not caches for the new implementation.

## Restart and integrity

Mapping records contain per-sector sequences and checksums for Ceto's metadata.
Payload checks belong to the consumer, primarily BlueStore. Local hits do not
rehash a whole object. Provider downloads still validate their expected version,
SHA-256, CRC and identity before cache admission.

An in-place overwrite may survive without its final mapping update if a crash
interrupts an unflushed write. Recovery therefore discards clean copies and
assigns recovered dirty sectors a fresh sequence above the catalog and prepared
jobs, then syncs the updated mappings before attachment. An older prepared job
can finish publication without cleaning those recovered sectors. This preserves
a stable local image across subsequent cache eviction and upload.

Recovery reads slot metadata, not payload history. A malformed required mapping
fails attachment; missing or changed allocated remote objects fail reads rather
than becoming zeros. The process-kill tests do not establish device-cache or
power-loss behaviour.

## On-device layout

The version-2 device starts with a 4 KiB identity header. It records the volume
and cache IDs, logical geometry, device capacity and slot count. Next come fixed
4 KiB slot mapping records, followed by aligned 64 KiB payload slots. Mapping
records contain a cache ID, physical slot, logical offset and at most 128 sector
sequences. Zero sequence denotes an absent sector. Unused slots have valid empty
mapping records; corrupt metadata is never interpreted as an empty slot.

The independent slot limit is checked before allocating the slot vector or
recovery index. Metadata is about 6.25% of payload-slot capacity, plus the device
header. Slot granularity can waste capacity for scattered small writes. Dirty
space is charged per slot, and dirty-sector admission has a separate limit.

Initialization is explicit and refuses an existing device header. The private
metadata directory has a separate exclusive lock and checksummed identity.
The device also has an exclusive lock. The owner record binds the cache to its
Linux machine identity, canonical device path and private metadata path.
