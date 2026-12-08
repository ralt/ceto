---
---
# Live inspection and usage estimates

## Connect Emacs

Install the locked dependencies with `./scripts/deps.sh install`, then start a
foreground Lisp process with a loopback Swank listener:

```sh
./scripts/repl.sh
# Choose another port, or zero to let the OS choose an unused port:
CETO_SWANK_PORT=4006 ./scripts/repl.sh
```

In Emacs, run `M-x slime-connect`, host `127.0.0.1`, port `4005` (or the printed
port). Use SLIME 2.30 to match the server from the pinned Quicklisp snapshot. Its
Emacs source is included in `.qlot/dists/quicklisp/software/slime-v2.30/` if your
editor does not already have a matching version. Swank is the SLIME server;
SLY uses a different server/protocol.

For a remote host, run the launcher there and forward the port from your laptop:

```sh
ssh -N -L 4005:127.0.0.1:4005 my-storage-host
```

Connect Emacs to the laptop's `127.0.0.1:4005`. This is full access to the Lisp
process, including its credentials and disk operations: keep it private. Swank
also respects an existing `~/.slime-secret`; SSH protects the remote connection.

From an existing Ceto Lisp process:

```lisp
(ceto:start-swank-server :port 4005)
(ceto:swank-server-state)
(ceto:stop-swank-server)
```

Only one Ceto-managed listener can run at once. Disconnecting Emacs leaves it
available for reconnection. Stopping the listener prevents new connections;
already connected inspectors remain usable until they disconnect. Manage this
listener through Ceto's functions so its state stays synchronized.

Loading the main ASDF system preloads Swank and its bundled REPL/inspection
extensions, without opening a socket. Start the listener after starting the
process; a future saved application image must also start it at runtime. There
is no daemon or volume-attachment configuration in the launcher yet: it opens
the live environment where sessions/stores can be created and inspected.
Swank's own [ASDF entry point](https://github.com/slime/slime/blob/v2.30/swank.asd)
and [server implementation](https://github.com/slime/slime/blob/v2.30/swank.lisp)
are the underlying protocol and lifecycle implementation.

Run `./scripts/test-admin.sh` for the local Swank regression harness. It verifies
actual loopback binding, evaluation and statistics inspection, reconnects,
repeated immediate start/stop, and listener restart while retaining live state.
It needs no Emacs installation, cloud credentials or containers. Reports and
worker logs are retained under `artifacts/admin/`.

## Inspect running objects

Ceto keeps operational state in the running Lisp image. Keep the session, ublk
server and store objects in your own Lisp variables; there is no global registry
that retains closed volumes. Snapshots return fresh lists without payloads,
credentials or request histories:

```lisp
(ceto:session-state *session*)
(ceto:ublk-server-state *server*)
(ceto:cache-state *session*)
(ceto:catalog-cache-state *session*)
(ceto/cloud:store-state *store*)
```

Session state includes device slots, dirty slots/sectors/bytes and admission
limits, accepted/flushed sequences, actual device flushes and redundant flushes,
cache counters and failure status. These describe local state, not remote stored
bytes. Inspect `(ceto:uploader-state *uploader*)` for configured workers,
active/peak slots, completed publications, the optional `:coalesce-delay`,
currently coalescing workers and the last error type. See
[offset-based chunks](chunks.md). ublk state includes the device path, instance token, queue depth,
maximum request size, foreign-buffer budget, shutdown phase and last IO error. Store state includes transfer limits
and active/peak transfers.

Session and cloud-store snapshots also contain `:statistics`, with `:elapsed-seconds` and
an `:operations` association list. READ/WRITE/FLUSH are session API calls;
GET/RANGE/PUT are object API calls. Each row reports calls, successes, failures,
capacity rejections, ownership conflicts, ambiguous writes, successful input and
output payload bytes, active/peak operations, and total/maximum elapsed seconds.
Failures include nonlocal exits. Latency includes lock waiting and I/O; total
latency can exceed wall time when calls overlap. Zero-length payloads are valid.
S3 `:dispatched` counts SDK invocations after admission and credential retrieval;
validation, capacity and credential failures do not increment it.

Counters start when their session/store object is created and disappear when it
is discarded. Reopening a session starts new counters; these are not durable
accounting records. Byte totals exclude headers and failed/partial transfers.
No per-key labels or unbounded samples are retained. The statistics lock is held
only for counter updates/snapshots, never across I/O. Instrumentation observes
errors without unwinding their original frames before the debugger sees them. Use differences between two
snapshots for interval rates and mean latency; counters are not reset in place.

## Estimate object-storage cost

Supply the rates for your provider, region and storage class in variables you
can change from the REPL. Ceto supplies observed GET/RANGE and PUT attempts.
It cannot infer bucket inventory, historical storage usage or billable network
traffic from those attempts, so supply those separately for the same interval.
Missing rates or usage produce NIL components and a NIL total, with an explicit
`:known-subtotal`. Supplying zero means a known zero charge.

```lisp
(defparameter *storage-prices*
  '(:get-per-1000 nil :put-per-1000 nil
    :storage-per-gb-month nil :egress-per-gb nil :currency "USD"))

;; Request estimate only until rates and external usage are supplied.
(apply #'ceto/cloud:estimate-cost *store* *storage-prices*)

;; Example of the usage input shape, not a provider price quotation:
;; 50 GB held for 24 hours; inventory must include any existing objects.
(apply #'ceto/cloud:estimate-cost *store*
       :storage-byte-hours (* 50 1000000000 24)
       :egress-bytes 0
       *storage-prices*)
```

The default units are decimal GB (1,000,000,000 bytes) and 730 hours per month;
`:gb-bytes` and `:month-hours` are explicit overrides. Storage cost is
`byte-hours / GB-bytes / month-hours * price-per-GB-month`. Request rates are per
1,000 attempts; GET includes ranges. No bucket listing or provider request is
made to produce an estimate.

An SDK invocation can fail before reaching the provider, and an ambiguous PUT
can commit despite a lost reply. Attempts therefore are a planning estimate,
not confirmed billable requests. Discounts, free allowances, tiered pricing,
minimum storage durations, version history, replication, retrieval charges and
taxes are not modeled. Successful downloaded bytes are not automatically billed
as egress: routing and provider policy determine that. Logical disk size and
local cache size are not remote stored bytes.

The current storage implementation and test evidence are described in
[S3 primitives](s3.md) and [validation](../notes/validation-evidence.md).
