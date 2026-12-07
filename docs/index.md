---
title: Ceto documentation
---
# Ceto documentation

Ceto turns object storage into Linux disks, using local SSDs for active data and
incoming writes. Applications connect through NBD (Network Block Device) and use
their usual storage stack. Ceph BlueStore is the first use case.

Ceto is a development prototype. Local flushes, background uploads, bounded
caches and cloud adapters are implemented; production deployment and clean
attachment on another machine are still unfinished.

## Understand the design

Start with [the architecture](architecture.md): what belongs on SSD, what goes to
object storage, and why flush durability is local. The
[alternatives comparison](alternatives.md) explains how this differs from other
object-backed storage projects.

## Run and inspect Ceto

Follow the [development guide](development.md) to install dependencies and run the
local tests. The [live operations guide](operations.md) covers Emacs connections,
limits, statistics and request-cost estimates.

The [PostgreSQL lab](integration.md) exercises the whole path through Linux NBD,
Ceph and RBD. Read [the testing findings](postgresql-findings.md) for the work
behind it, and [validation](validation.md) for actual results and limits.

## Read the protocol details

- [Local persistence and recovery](persistence.md)
- [Offset chunks, publication and reclamation](chunks.md)
- [Clean SSD caching](clean-cache.md) and [bounded metadata caching](catalog-cache.md)
- [NBD protocol and request admission](nbd.md)
- [S3](s3.md), [Azure and GCS](cloud-adapters.md)
- [Stress tests](stress-testing.md) and [the container baseline](lab.md)
