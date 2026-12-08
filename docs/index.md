---
published: true
title: Object storage for Linux disks
description: Use object storage for capacity and a local SSD for the data your applications use most.
---
# More disk, less local storage

Ceto turns object storage into Linux disks through NBD (Network Block Device).
A local SSD keeps active data and incoming writes close to your applications;
object storage holds the rest.

A 1 TB volume could use 50 GB of local SSD. The SSD needs room for frequently
used data and writes waiting to upload, rather than the entire volume.

## Keep your storage stack

Applications see a normal block device and use their usual filesystems and
tools. With Ceph, RBD volumes, snapshots, clones and replication stay in place.
Adapters support Amazon S3, Azure Blob Storage and Google Cloud Storage.

## Write locally, upload in the background

A flush persists writes on the local SSD without waiting for object storage.
Ceto combines changes locally before uploading them. Reads use local data when
available and fetch missing data from object storage.

That makes the local SSD part of the durability boundary. Until upload finishes,
it holds the newest copy. With Ceph, replication provides the surviving copies
needed to recover from a failed SSD. Other consumers need their own redundancy.

[How it works and the tradeoffs](architecture.md)

## Size for the workload

Frequently accessed data benefits from the local cache. Workloads that outgrow
it fetch more data from object storage. Sustained writes also need enough upload
capacity to keep the SSD from filling; writes wait when the dirty-data limit is
reached.

[Benchmarks and sizing considerations](benchmarks.md) · [Reliability](validation.md)

## Try Ceto

Ceto is a development prototype. Local persistence, background uploads and cloud
adapters are implemented and tested locally. Production deployment and moving a
volume cleanly between machines remain unfinished.

The [repository](https://github.com/ralt/ceto) includes a
[development guide](https://github.com/ralt/ceto/blob/main/docs/development.md)
and a [local Ceph/PostgreSQL lab](https://github.com/ralt/ceto/blob/main/docs/integration.md).
