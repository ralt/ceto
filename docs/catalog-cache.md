---
---
# Bounded catalog metadata cache

Ceto keeps a small RAM cache of frequently used chunk metadata: disk offset,
publication sequence, checksum, provider version and the record's position in the
local catalog. It avoids scanning and decoding the whole catalog on every hit.

This cache is disposable. The device mappings and publication catalog remain authoritative;
restarting the process rebuilds entries on demand. No disk format changes and no
acknowledged writes depend on retaining the cache.

## Limits and live inspection

Each volume defaults to **1,024 entries** and **1 MiB of retained byte vectors**,
independently of its dirty cache, payload slots and logical disk size. The byte
budget counts the encoded record, token and digest copies. The entry limit bounds
hash cells, Lisp structures, keys and LRU bookkeeping; it is not a measured hard
RSS limit. No access history or volume-sized map is retained.

```lisp
(ceto:catalog-cache-state *session*)
(ceto:configure-catalog-cache *session* :byte-budget 1048576 :entry-limit 1024)
;; Disable and discard cached metadata, without touching cached data:
(ceto:configure-catalog-cache *session* :byte-budget 0)
```

Configure this after chunk backing is enabled. Limits are process-local and reset
to the defaults on attachment; they are not recovery metadata. Maximum accepted
limits are 16 MiB and 65,536 entries. State includes hits, misses, scans, evictions,
invalidations and bypasses. LRU eviction and shrinking affect speed only.

## Integrity and publication

A cache hit reads and validates the catalog header, then compares the selected
record's disk bytes with the validated cached copy. It reads at most 689 bytes
for these checks. Missing files, damaged headers and changed record bytes cannot
be silently served from RAM. A changed record falls back to a complete validated
scan. Cache misses always consult disk; absence is never cached as a hole.

Publication still streams, checksums, fsyncs and atomically replaces the on-disk
catalog before local sectors become clean. While copying, it records new positions only
for entries already admitted to the bounded cache. After the replacement is
durable, it updates those positions and admits the newly published entry. An
insertion can shift later records without invalidating every unchanged hot entry.

The temporary position list has at most the configured number of entries, plus
one bounded newly encoded record. It contains references and offsets, not a
second copy of the catalog or cached byte vectors. Any failure during replacement,
including after rename, clears the RAM cache so disk reconciliation decides what
happens next. Readers and replacement serialize cache metadata operations;
local device flushes do not acquire this cache lock.

## Tradeoffs

A warm hit does a small disk read, usually satisfied by the OS page cache. This
keeps corruption detection for the selected metadata instead of trusting a
long-lived RAM copy. Unrelated damaged records are detected on the next full
scan, publication or attachment, rather than by every warm lookup.

A miss still scans the catalog, and publication still rewrites it. This cache
reduces repeated lookup work; it does not replace the catalog with a paged index.
The [SSD LFU cache](clean-cache.md) holds payload chunks separately. See
[PostgreSQL engineering notes](../notes/postgresql.md) for measurements and limits.
