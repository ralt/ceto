# Journal-driven upload

Ceto can upload a session's locally durable journal records as immutable remote
segments. This is the first publication stage: reads still use the local journal,
no journal space is reclaimed, and the volume's dirty marker stays set. It does
not yet provide a remotely restored volume, compaction, clean detach or cold reads.

## Work stays on disk

There is no in-memory upload queue. The journal holds pending payloads. One small
`upload-pending` descriptor in the private cache fixes the active batch's source
range and content hash before any upload mutation. It contains metadata, not a
second copy of the payload. New writes continue into the journal behind it.

One worker per attached session performs these steps:

1. Verify the dirty owner and read the published upload checkpoint. Reconcile it
   with the local `upload-frontier` and any prepared descriptor.
2. Read a bounded batch of committed journal frames from disk. Persist its
   descriptor and sync the directory before sending data.
3. Create its immutable segment at a SHA-256-derived key. If that key already
   exists, require exactly the same bytes rather than overwriting it.
4. Conditionally replace the upload checkpoint after the segment exists.
5. Persist the local publication frontier, then remove the prepared descriptor
   and sync the directory. Continue from the journal's next committed record.

A crash or lost response leaves enough state to repeat this reconciliation. A
prepared batch's identity and boundaries stay fixed even if more writes arrive.
This bounds an interrupted attempt to one outstanding segment per session rather
than creating a new orphan on each retry. No LIST ordering, transaction spanning
objects or unconditional metadata replacement is used.

The upload checkpoint is separate from the volume's ownership head. It records
archive progress; it does not authorize discarding the dirty cache. A local
frontier ahead of the remote checkpoint, divergent metadata, missing required
recovery state or corrupt committed bytes fails the operation. Ceto does not
silently restart publication from an older frontier.

## Run and inspect

After attaching a volume session with its object store:

```lisp
(defparameter *uploader*
  (ceto:start-uploader *session* :batch-bytes (* 2 1024 1024)))

(ceto:uploader-state *uploader*)
(ceto:stop-uploader *uploader*)
```

The background worker scans existing durable work at startup. Successful FLUSH
advancement wakes it with a coalesced generation signal; idle workers sleep
without polling the provider. Provider failures or temporary transfer-admission
rejections trigger reconciliation after `:retry-delay` (default five seconds).
Local I/O, corruption, ownership and permanent batch-budget failures stop the
worker for operator attention. Inspect `:running` and `:last-error`, repair the
cause, stop the old controller and start another one. The error field retains
only the condition type; manual stepping preserves the original debugger frames.

For controlled operation and debugging:

```lisp
(defparameter *uploader* (ceto:start-uploader *session* :background nil))
(ceto:upload-next-batch *uploader*) ; published sequence, or NIL if no durable work
```

Only one controller can own a session. Closing the session first stops and joins
it, then closes the journal. Raw journal close is rejected while a controller is
attached. Stop waits for in-flight work to finish or reach the provider's timeout;
it does not kill a thread in the middle of an uncertain mutation. No operation
implicitly flushes accepted writes or clears the volume's dirty marker.

State includes batch and verification budgets, background/running/stopped flags,
last error type, known published sequence/end and unpublished durable **journal**
bytes, including framing. Initial progress is unknown until checked. The
`:published-batches` counter counts completed new publications by this controller;
reconciled or earlier progress is reflected in the frontier instead. Published
bytes remain in the local journal, so the existing capacity backpressure still
applies even when upload has caught up. Provider request/byte counters and
[usage estimates](operations.md) include uploader traffic.

## Bounds and validation

The active outgoing segment defaults to 2 MiB, configurable from 4 KiB to 16 MiB.
Known provider body limits are checked at startup. The batch must also contain
a complete journal record plus
152 bytes of segment framing. A too-small budget signals `upload-budget-exhausted`;
it is never enlarged from untrusted metadata. An existing prepared batch must
still fit after an operator changes the budget.

Committed data is read through an independent file descriptor, outside the
session/journal locks. Upload network I/O holds neither lock, so accepted writes,
READ and FLUSH can progress during a slow upload. Only complete records at or
below the captured durable frontier are eligible. Unflushed accepted writes are
not uploaded.

RAM does not scale with journal length: one active capped batch, bounded codec/
transport copies, one journal record (up to 1 MiB plus framing), one remote
verification range (at most 1 MiB and no larger than a known provider body limit), and small descriptors. Only one verified
checkpoint's metadata is cached. There are no retained payload histories or
in-memory lists of pending work. Library scratch space, GC and process RSS remain
separate from these explicit buffer bounds.

On first observing a checkpoint, Ceto compares its segment hash against the
local source and reads the remote segment in version-checked ranges to verify
SHA-256. A running controller can reuse its bounded verified-metadata cache.
This checks the tip, not every older remote segment. Full-chain recovery and safe
reclamation still need their own protocol and validation.

## Format version 1

Existing journal and ownership formats are unchanged. New records use the same
little-endian CETO envelope and CRC-32. IDs below are 16 bytes; hashes are 32 bytes.

- Kind 7, remote upload head/local `upload-frontier`: volume, cache, journal
  generation and owner IDs; first/last sequences (u64); source start/end (u64);
  previous segment hash; current segment hash; segment size (u32); token kind
  (u8), length (u32) and bytes (up to 512). Token kind 1 is an opaque printable
  ASCII string; kind 2 is the test memory store's positive decimal integer.
- Kind 9, local `upload-pending`: the same descriptor with token kind/length zero.
- Kind 8, immutable segment: volume/cache/journal/owner IDs; first/last sequences;
  source start/end; previous segment hash; raw-frame byte length (u32); original
  checksummed journal write frames. Its fixed payload header is 132 bytes; total
  framing is 152 bytes including the CETO envelope/checksum.

Keys are `volumes/<volume>/uploads/<owner>/head` and
`volumes/<volume>/uploads/<owner>/segments/<sha256>`. The segment hash covers the
whole encoded object, including its previous hash and identity. Provider versions
remain comparison tokens, not content checksums. The existing same-host/private-
cache ownership rules still apply; this adds no distributed writer fencing.

Run the normal Lisp, S3, cloud and NBD harnesses. The cloud harness also SIGKILLs
publishers at four persistence boundaries for each provider. Reports, source
journals, prepared descriptors and failed remote objects are retained. See
[validation evidence](validation.md#journal-driven-uploader).
