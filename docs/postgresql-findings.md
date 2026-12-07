---
---
# PostgreSQL findings

Ceto's local storage engine now writes directly into a block-device cache.
A flush syncs payloads and mapping metadata together. Local reads use requested
ranges instead of hashing entire cached objects. See [the architecture](architecture.md)
and [persistence details](persistence.md) for the integrity choices.

The PostgreSQL comparison is being rerun on fresh caches after this format
change. Results from the previous engine do not describe the current code.
Current measurements will cover both database sizes, cold/warm transactions,
SQL workloads that reach the block layer, upload-on/off controls and integrity
checks. The [reproduction guide](integration.md) describes the lab.

## What the measurements must show

A PostgreSQL buffer miss can still hit the OS page cache. Read diagnostics must
therefore record PostgreSQL block reads, actual kernel RBD reads and, for Ceto,
NBD session reads. Small primed hot sets and broader Zipf range queries separate
local-cache behavior from remote misses. Provider/cache counters establish actual
cache pressure; total database size does not measure the active working set.

Warm-write controls first warm PostgreSQL, then compare uploads running, stopped
and running again. Profiling uses separate passes so its overhead does not enter
the headline throughput figures. Balance/history checks and database restart
verification remain required. Durability settings stay enabled throughout.

## Costs that remain relevant

The foreground path has no object-storage requests. The uploader still shares
CPU, device bandwidth and bounded local snapshot locks with foreground IO.
Conditional publication and the sorted disk catalog add background work. The
current read/publication gate can delay a cache miss while uploads are active.

The local Azurite emulator shares the guest's CPU and filesystem. Upload-on/off
results include that resource competition and cannot directly predict off-host
cloud performance. Short runs on one physical host establish local behavior,
not sustained production capacity or machine-loss durability.
