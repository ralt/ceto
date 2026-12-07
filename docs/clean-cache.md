---
---
# Clean SSD cache

The journal protects writes that have not reached object storage. The clean cache
keeps copies of chunks that are already safe remotely. Evicting a clean copy costs
a future download; it cannot lose an acknowledged write.

The policy is aging LFU with probation:

- A newly fetched or published chunk starts in probation.
- A cache hit promotes it into a protected group. Frequently used chunks beat
  less frequently used chunks; older accesses break ties.
- Protected data is limited to three quarters of both the disk and entry budgets.
  When it grows too large, the least popular protected chunk returns to probation.
- New data uses free capacity first. At capacity, it evicts probation before
  protected data. A one-off scan therefore mainly replaces other one-off reads.
- Frequency counters periodically halve, allowing new hot data to replace an old
  hot set. Counters saturate at 255 rather than growing without a bound.

The tradeoffs are local file access, periodic scans of a bounded metadata table
for aging/eviction, and another local copy after upload.
Keeping hot data locally avoids repeated object requests and full-chunk downloads.
Popularity resets after restart; retained chunks are verified on first access.

## Configure and inspect

Initialize offset chunks with `start-uploader`, then enable the clean cache:

```lisp
(ceto:configure-clean-cache *session*
  :byte-budget (* 64 1024 1024)
  :entry-limit 1024
  :aging-interval 1024)
(ceto:clean-cache-state *session*)
```

Disk bytes and RAM entry count are independent limits. Defaults are 64 MiB of
encoded cache files, at most 1,024 metadata entries, and aging every 1,024 cache
accesses. Logical volume size never determines either budget. An operator can
configure up to 65,536 entries; unused disk capacity is preferable to exceeding
the RAM limit. There is no retained payload cache in the Lisp heap.

The same call changes limits live while publication is quiesced. Reducing the
byte budget evicts clean copies. Changing the entry limit clears clean copies
before resizing metadata. A zero-byte budget disables payload admission. These
operations leave dirty journal records intact. Configuration persists with the
original private cache; session attachment reloads it automatically.

State reports occupied encoded bytes, entry count and both limits, aging interval,
hits, misses, evictions, stale-version invalidations, corrupt copies and bypasses.
`:read-bytes` counts bytes explicitly read from clean files, including entry
metadata and full verification reads; it is not a physical-device IO counter.
Counters reset on restart. Provider request counters remain separate: a cache hit
does not dispatch a remote request.

## Integrity, restart and bounds

The local chunk catalog remains authoritative for the expected sequence, digest
and provider version. Each clean file contains a kind-15 entry with no provider
token, followed by its exact kind-14 chunk object. Range hits check file length
and checksummed entry identity, seek to the requested payload offset and read
only that range. A stale, missing, truncated or malformed copy is discarded and
fetched from the provider; failure never becomes zeros.

Ceph BlueStore is the primary consumer and already checks application data.
Ceto therefore trusts live clean payload bytes after admission instead of
rehashing a whole chunk on every small read. Payload bit rot occurring after
admission is left to the consumer's integrity checks; Ceto does not automatically
refetch it on a normal range hit. General-purpose users need to account for this
local-disk integrity model.

Only verified downloads and confirmed publications are admitted as trusted in
the current process. After restart every retained entry starts untrusted: its
first access verifies the whole object's SHA-256, CRC and identity before it can
serve direct ranges. This catches torn unsynced copies without adding a durable
cache format or payload-sized RAM retention. The trust flag adds one field per
already bounded metadata entry. Upload merges always verify the whole cached
chunk, even if trusted, so damaged clean bytes cannot silently enter a new
remote publication. Provider responses retain their full checks.

Only confirmed publications and verified downloads enter this cache. Newer local
writes are resolved by the journal overlay. Changing a remote chunk replaces the
cached version while preserving its existing popularity when possible.

Kind 16 stores volume/cache/journal/owner IDs, byte budget, entry limit, aging
interval and chunk size in a checksummed configuration record. Attachment bounds
all fields before allocating the slot vector and streams slot metadata without
loading the payload set. Full payload verification is deferred until first access
in each process. Heat is
reconstructed as probation entries with frequency one.

Files are fixed names `clean-slot-N` within the private cache, with at most the
configured entry count. One reusable `clean-next` file is the scratch allowance,
up to one chunk plus framing. Filesystem allocation rounding and metadata require
additional headroom beyond the encoded-byte budget. These are explicit allocation
bounds, not a measured hard process RSS or physical filesystem quota.

Clean payload copies do not require fsync: a torn or missing copy is disposable.
Configuration uses durable atomic replacement. Cache write errors are counted as
bypasses and do not invalidate a successful remote publication or prevent safe
journal reclamation. The journal and catalog retain their stricter durability
rules. Real physical reservation for dirty writes remains separate work.
