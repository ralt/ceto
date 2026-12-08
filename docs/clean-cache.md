---
---
# SSD cache policy

The same device slots hold incoming writes and remotely durable cached sectors.
A slot containing any unpublished sector is dirty and cannot be evicted. Once
publication is durable, those sectors become clean; keeping them avoids future
downloads.

The policy is aging LFU with probation:

- Newly admitted regions start in probation.
- Repeated application reads promote them into a protected group.
- Protected regions occupy at most three quarters of the slots.
- Eviction prefers clean probation entries, then clean protected entries, using
  frequency and oldest access to break ties.
- Periodic aging halves frequencies and lets an old hot set lose protection.
- Upload snapshot reads do not manufacture application heat.

Each slot reserves 64 KiB even for a small scattered update. That reduces mapping
and allocator overhead but makes locality important when sizing the SSD. Metadata
uses another 4 KiB per slot. Logical sectors remain independently configurable.

## Bounds and inspection

Choose the slot limit when formatting the cache device. It caps the slot vector,
index cardinality and fixed-size presence/dirty bitmaps before allocation.
Increasing physical device capacity never silently increases the RAM limit.

Inspect `(ceto:cache-state session)`. It reports slot and entry counts, dirty
slots/sectors/bytes, dirty limits, sequences, device flushes and redundant flushes,
hits, misses, evictions, bypasses and explicit local read bytes. These are bounded
process-local counters, not physical-device traffic or hard RSS measurements.

`(ceto:clear-clean-cache session)` discards clean sectors while preserving dirty
bytes. It is useful for cold-cache tests. Change admission bounds with
`set-session-limits`; see [live operations](operations.md).

## Integrity, restart and bounds

The cache stores checksummed slot mappings separately from aligned payloads on
the same block device. A normal local hit uses its trusted in-memory mapping and
reads the requested payload range. Mapping metadata is checked on recovery,
mutation and upload snapshot capture. Known metadata corruption poisons the
cache; it is not interpreted as missing data.

Ceph BlueStore is the primary integrity target and checks application data.
Ceto therefore leaves live local-payload corruption to the consumer's checks.
Other users need to account for that local-disk integrity model. Downloads retain
full object verification before admission.

After a crash, data may contain unflushed in-place writes. Ceto invalidates clean
copies and assigns dirty sectors a fresh sequence before resuming uploads. This
keeps the recovered local image stable when older prepared jobs reconcile.
The cost is a cold clean cache after restart. Dirty data survives on the original
device; recovery reads mapping records rather than payload history.

The device and its private ownership/publication directory are both required.
See [persistence details](persistence.md) and [the upload protocol](chunks.md).
