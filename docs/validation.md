---
published: true
title: Reliability and project status
---
# Reliability and project status

Ceto is a development prototype with a local-disk durability contract. A
successful flush persists writes and their mappings on the local SSD. Uploads
happen in the background, and the SSD remains essential until they finish.

## What is checked

Local tests cover persistence, bounded cache use, recovery, cloud-adapter behavior
and native block frontends. The integration lab runs PostgreSQL on replicated
Ceph RBD through real kernel block devices inside a private VM.

| Area | Validation |
| --- | --- |
| Local persistence | Seeded byte models, repeated overwrite/reopen checks, limits and metadata corruption |
| Crash recovery | Separate-process kills around write, flush and publication boundaries |
| Native ublk | Kernel IO, geometry, concurrent byte models, backpressure, shutdown and process-death recovery |
| Cloud adapters | S3, Azure Blob Storage and GCS against local HTTP emulators and injected faults |
| Ceph and PostgreSQL | Three replicated BlueStore OSDs, SQL consistency checks and database restart verification |

The [benchmark page](benchmarks.md) describes the workload and performance
conditions. Detailed test receipts and source provenance are maintained in the
repository's [validation record](https://github.com/ralt/ceto/blob/main/notes/validation-evidence.md).

## What this does not establish

Process-kill tests do not prove behavior during physical power loss or a device
that does not honor flushes. Local emulators do not establish live-cloud
performance or every provider's authentication and failure behavior. Three Ceph
OSDs on one physical host do not demonstrate independent-machine durability.

Clean detach and attachment on another machine, distributed writer fencing and
production deployment remain unfinished. Recovery currently needs the original
cache device, private metadata directory and Linux machine identity. Copying that
state does not establish safe ownership elsewhere.

## Choose the right redundancy

Ceto does not replicate dirty writes between its own daemons. Ceph users keep
Ceph's replication and recovery. Other consumers need their own redundancy for
local disk loss. An object-backed volume with unpublished writes should not be
treated as an independently durable remote backup.
