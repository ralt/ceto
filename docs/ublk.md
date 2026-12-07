---
---
# ublk or NBD?

**Keep NBD for now. ublk is worth a controlled comparison, but switching the
frontend would not remove the upload and catalog costs exposed by PostgreSQL.**

This evaluation followed the complete [PostgreSQL rerun](postgresql-findings.md)
on 2026-12-07. It is an architecture and source review, not a measured ublk speedup.

## What the results tell us

Ceto's primed SQL read case delivered 84% of direct-Ceph throughput, with some
remote misses. Warm writes reached 102 TPS with uploads running, 256 with them
stopped and 97 after resuming, against 639 for direct Ceph. The local-only
write/flush component cost 0.44 ms versus 0.30 ms direct.

There is room to improve foreground IO, but the strongest evidence concerns
background chunk processing and shared resources. Changing attachment cannot
remove remote-object hashing, catalog replacement or emulator CPU contention.

## What changes with ublk

The kernel's [ublk interface](https://docs.kernel.org/6.18/block/ublk.html) uses
blk-mq queues, tagged requests, mapped descriptors and `io_uring` commands.
It supports explicit queue depths and device geometry. Optional recovery modes
can retain the device across a server restart; request reissue can duplicate
writes. Those modes still require the server to recover its own state.

| Consideration | Current native NBD service | Native ublk frontend |
| --- | --- | --- |
| Integration | Unix socket, protocol codec and kernel connector already exercised | Device control, rings and request-buffer lifetime need integration |
| Dispatch | Current server uses bounded read/write workers | Multiple hardware queues offer a route to more parallel dispatch |
| Payload movement | Socket transport and bounded copies | Different buffer mechanisms; a copying Lisp adapter would not automatically be zero-copy |
| Live operations | Existing Swank inspection and controls | Can retain the same Lisp storage engine and operational objects |
| Durability | Tested local FLUSH and crash-recovery contract | Must preserve the same ordering and recovery contract |
| Evidence here | Full Ceph/RBD/PostgreSQL lab and fault tests | Source review only; no Ceto ublk timing or correctness run |

The host and lab kernel is `6.12.118+deb13-amd64`, configured with
`CONFIG_IO_URING=y` and `CONFIG_BLK_DEV_UBLK=m`. That establishes build support,
not tested feature availability. Newer documentation includes capabilities that
must not be assumed on this kernel; negotiate required features explicitly.

Ceto's current per-volume read/publication gates would still serialize work.
More kernel queues cannot remove those storage-engine locks by themselves.

## Keep the engine in Lisp

The established C library is
[libublksrv](https://github.com/ublk-org/ublksrv). Its build uses liburing; the
library can be built separately from its C++ utility. I did not identify an
established Common Lisp ublk binding in this review. A direct implementation of
rings and kernel layouts in Lisp would add infrastructure we should reuse.

If a native frontend becomes justified, use a small C interface around
libublksrv and call it from SBCL. Keep storage, ownership, durability and live
inspection in Lisp. This is a proposed integration boundary, not a prototype.

The reviewed [callback API](https://github.com/ublk-org/ublksrv/blob/4a67931ff8339aa051449f3088acdcf448ac6aa4/include/ublksrv.h)
supports target IO completed outside its queue thread, with event notifications
back to that thread for completion. That gives us an integration route without
calling arbitrary Lisp code from foreign-created threads. The
[event example](https://github.com/ublk-org/ublksrv/blob/4a67931ff8339aa051449f3088acdcf448ac6aa4/demo_event.c)
shows synchronous and asynchronous worker arrangements.

Use a fixed request table, bounded foreign buffers and SBCL-owned workers. A
request's buffer stays valid until completion; an asynchronous pointer must never
outlive a movable Lisp object's pin. Budget queue count × depth × buffer size
separately from cache metadata and payload capacity. These are transient active
requests, not a pending-upload queue.

Multiple queues must not break FLUSH ordering. Backpressure must preserve
progress for accepted writes, reads and flushes. Recovery must validate the
original cache and metadata before accepting IO, and kernel request reissue must
not be enabled without replay/ordering tests. Start with copying buffers; prove
the boundary before pursuing zero-copy.

Adding libublksrv/liburing as runtime dependencies would require review and user
approval. This evaluation adds neither to the application or dependency lock.

## Smallest useful experiment

Upstream [nbdublk](https://www.libguestfs.org/nbdublk.1.html) can attach an NBD
server as a ublk device, including through a Unix socket. It requires the Linux
ublk module and normally root. That permits this comparison while keeping the
same Ceto process and storage engine:

```text
kernel NBD -> Unix NBD socket -> Ceto
kernel ublk -> nbdublk -> Unix NBD socket -> Ceto
```

This isolates the attachment choice more closely than rewriting the engine.
It still has NBD framing and an extra userspace client, so it cannot establish
the performance of a native Lisp-to-ublk frontend. A loss would not rule out a
native frontend; a gain would be useful evidence for further work.

First prove matching 4 KiB geometry, 1 MiB request limits, FLUSH, bounded admission
and error behavior. Then compare short matched local IO controls and the same
PostgreSQL matrix, alternating run order and recording CPU, tail latency and
cache/provider traffic. Keep all module/device operations inside the guarded VM.
Only follow with a native frontend if the measured benefit justifies the extra
buffer, scheduling and recovery surface.

NBD remains the implemented interface. Reducing repeated chunk/catalog work is
the clearer immediate performance opportunity; ublk remains a plausible later
frontend rather than an assumed fix for the current write gap.
