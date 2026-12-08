---
published: true
title: How Ceto works
---
# Local speed, object-storage capacity

Ceto presents a Linux block device through ublk. Applications use that disk as
usual, while Ceto divides storage between a local SSD and an object store.

```text
Application -> Linux block device -> Ceto -> local SSD
                                         -> object storage
```

The SSD holds active data and incoming writes. Object storage holds fixed-size
regions of the volume. Memory has its own limits, independent of both volume
size and SSD capacity.

## Writes become durable locally

Writes update cached sectors on the SSD. A flush syncs their data and mappings
together, without waiting for an object-storage request. Repeated overwrites use
the same cache space rather than growing a write history.

Background workers combine changes and replace the corresponding remote objects.
Writes to a region that is absent locally do not first download that region;
the uploader fetches any missing bytes when assembling its replacement.

The tradeoff is that a completed flush guarantees local durability. The SSD
remains essential until upload finishes. If dirty local state is lost, Ceto
refuses to attach an older remote image. Redundancy and disk-loss recovery belong
to the consumer; with Ceph, replication supplies those surviving copies.

## Keep useful data nearby

Reads use the newest local sectors and fetch missing regions from object
storage. The cache favors frequently accessed data, lets old popularity fade,
and resists one-off scans. Unpublished writes stay pinned until safely uploaded.

Local data is stored in 64 KiB slots. A scattered small write can reserve a whole
slot, so SSD sizing depends on access patterns as well as payload volume. Logical
sector size and remote object size are separate choices.

## Keep resource use bounded

Dirty data, cache metadata, request buffers and concurrent uploads have separate
limits. Pending uploads come from persistent cache state. If writes arrive faster
than they can be uploaded, Ceto eventually pauses new write admission until space
becomes available. Reads and flushes remain serviceable within the bounded
request queues.

Uploads share CPU and local storage with foreground IO. They do not add a remote
round trip to every write, but their resource use can still affect latency.
Larger remote objects reduce request counts while transferring more data after
small changes. [Workload measurements](benchmarks.md) matter when choosing sizes.

## Integrity and recovery

Ceph BlueStore is the primary target for integrity choices: it checks application
data, while Ceto protects its own mappings, ownership and publication metadata
and verifies downloaded objects. Other consumers need their own application-data
integrity checks.

Restart recovery requires the original SSD, private metadata directory and host
identity. Corrupt required metadata fails attachment. Clean cached copies can be
fetched again; dirty data is recovered before IO resumes. These ownership checks
do not provide distributed fencing or make copied caches safe for takeover.

| Choice | Benefit | Tradeoff |
| --- | --- | --- |
| Local flush durability | Writes do not wait for object storage | Dirty SSD loss needs consumer redundancy |
| A bounded SSD cache | Logical disks can exceed local capacity | Cache misses fetch from object storage |
| Fixed offset-based objects | Simple remote layout and replacement | Small changes can require a larger transfer |
| Independent resource budgets | Capacity does not imply matching RAM use | Sustained pressure can delay new writes |

See [reliability and current limits](validation.md). Implementation details are
available in the repository's [persistence](https://github.com/ralt/ceto/blob/main/docs/persistence.md)
and [upload protocol](https://github.com/ralt/ceto/blob/main/docs/chunks.md) documentation.
