# Azure Blob Storage and Google Cloud Storage

The main `ceto` ASDF system loads both adapters and their runtime dependencies.
They implement the same whole-object read, conditional create/replace and exact
version-checked range operations as [S3](s3.md). They can hold the volume's dirty
ownership marker. The [journal uploader](upload.md) uses these primitives for immutable segments
and conditional progress checkpoints. Remote-backed volume reads remain unfinished.

## Azure Blob Storage

Provision a storage account and container, then supply an access-token callback:

```lisp
(defparameter *azure*
  (ceto/azure:make-azure-store
   :account "myaccount" :container "ceto-volumes"
   :credential-source #'my-entra-storage-access-token))
```

The default `:authentication :bearer` uses a Microsoft Entra access token for
Azure Storage. Alternatively, `:authentication :shared-key` expects the callback
to return the account's base64 shared key. The callback runs for each admitted
request and Ceto copies its result; the callback must bound its own I/O. Credential
discovery and token refresh belong
to the callback. Credentials never enter Ceto's disk formats or snapshots.

The default endpoint is `https://<account>.blob.core.windows.net`. A custom
`:endpoint` must be a root URI without user information, path prefix, query or
fragment. For the existing local Azurite lab:

```lisp
(ceto/azure:make-azure-store
 :account "ceto" :container "existing-container"
 :endpoint "http://127.0.0.1:11000" :emulator t :allow-insecure-http t
 :authentication :shared-key :credential-source #'lab-account-key)
```

`:emulator t` adds the account to the URI path. Shared Key canonicalization
includes that path, conditional headers and ranges. Ironclad computes HMAC-SHA256;
cl-base64 encodes it. REST version `2023-11-03` is explicit. Writes use BlockBlob,
`If-None-Match: *` for creation and `If-Match` for replacement. Returned strong
ETags are opaque tokens. HTTP 412 signals `ownership-conflict`; a create receiving
HTTP 409 counts as a conflict only with Azure's `BlobAlreadyExists` code.
A whole-object HTTP 404 returns NIL/NIL only for `BlobNotFound`, not a missing
container or a generic HTTP failure.

## Google Cloud Storage

Provision a bucket and supply a Google OAuth access-token callback:

```lisp
(defparameter *gcs*
  (ceto/gcs:make-gcs-store
   :bucket "my-ceto-bucket"
   :credential-source #'my-google-storage-access-token))
```

The adapter uses the JSON API at `https://storage.googleapis.com`, with simple
media uploads and media downloads. Generation tokens are positive decimal
strings, not ETags. Creates use `ifGenerationMatch=0`; replacements and ranges
send the exact expected generation. A range must also return that generation,
the exact requested bytes and a matching Content-Range.

YASON parses the upload response and checks its bucket, object name and generation.
Metadata/error bodies are capped at 4 KiB and JSON nesting at 32; duplicate required
fields, trailing data and malformed metadata fail. A mutation whose response
cannot be validated is ambiguous even if the server returned success.

A media-download 404 does not reliably distinguish missing object from missing
bucket. Ceto confirms bucket identity with a separate metadata GET before
returning NIL/NIL. This requires `storage.buckets.get` in addition to the object
permissions and counts as another dispatched GET in the usage estimate. A
forbidden, missing or unverifiable bucket fails the read. No bucket inventory or
LIST operation is needed.

For the local emulator, use `:endpoint "http://127.0.0.1:14443"` and explicit
`:allow-insecure-http t`. Its bearer tokens are placeholders; the emulator does
not establish that a real Google account's token, IAM policy or refresh works.

## Bounds, inspection and failures

Both constructors accept independent `:body-limit` (default 4 MiB, 4 KiB–16 MiB),
`:concurrency` (default four, one–64), `:request-timeout` (default 20 seconds,
positive and at most 300) and `:ca-file`. Admission precedes credential retrieval
and payload copying. No internal waiting queue or transfer thread is created.
TLS verifies trust and hostname. Redirects, proxies, automatic retries and content
decoding are disabled. The endpoint remains fixed while credentials can rotate.

Drakma handles HTTP/TLS and Chunga handles chunk framing. Known lengths are
checked before allocating; chunked bodies use capped buffers, including a final
private copy. Unknown or ambiguous framing and compressed content are rejected.
Error/metadata responses use their separate 4 KiB budget. These bounds do not
claim a hard process RSS or HTTP-header/parser bound.

```lisp
(ceto/cloud:store-state *gcs*)
(ceto/cloud:set-credential-source *gcs* #'new-token-source)
(ceto/cloud:estimate-cost *gcs* :get-per-1000 my-read-rate
                                  :put-per-1000 my-write-rate)
```

These provider-neutral functions also accept S3 stores. Existing `ceto/s3`
inspection, credential-update and estimate functions remain available. Cost rates
and measured storage/egress inputs follow [the operations contract](operations.md).
PUT counters describe object writes, including GCS's HTTP POST upload endpoint.

Confirmed conditional conflicts are distinct from uncertain mutation outcomes.
Other failed dispatched mutations signal `ambiguous-object-write`; reopening the
original private cache reconciles a lost dirty-claim reply. No blind mutation
retry is performed. Local WRITE and FLUSH remain independent of provider I/O
after session attachment.

## Local verification and dependency choices

```sh
./scripts/deps.sh install
docker compose up -d s3mock azurite gcsmock
./scripts/test-cloud.sh
./scripts/test-s3.sh
```

The harness needs Python 3, SBCL, Docker and the OpenSSL command-line tool. It
reuses the existing Azure Python SDK for exact-fixture setup/cleanup, Azurite for
Shared Key validation and fake-gcs-server 1.56.1 for GCS conditional uploads. The
GCS image is pinned by digest in Compose and persists its state in the project
volume. Failed objects, reports and logs are retained under `artifacts/cloud/`;
successful cleanup is limited to keys recorded by that run. The S3 service is used
for its existing tools image, without starting Ceph.

The pinned GCS emulator enforces write-generation preconditions but ignores
read-generation preconditions. Ceto's returned-generation check catches those
stale reads; a separate HTTP 412 fixture checks conflict mapping. Injected HTTP
faults are separate from the emulators' normal object behaviour. No live cloud
or managed-identity/refresh integration has been verified.

The [SDK survey](storage-sdks.md) did not find a maintained Lisp Azure/GCS client
with the required bounds. Reuse Drakma, Ironclad and the already-loaded cl-base64
rather than duplicating HTTP, TLS or crypto. YASON is the approved JSON parser.
All are loaded through the existing pinned Qlot snapshot; test libraries remain
outside the runtime system.

Protocol references: [Azure conditional headers](https://learn.microsoft.com/en-us/rest/api/storageservices/specifying-conditional-headers-for-blob-service-operations),
[Azure Shared Key](https://learn.microsoft.com/en-us/rest/api/storageservices/authorize-with-shared-key),
[GCS insert](https://docs.cloud.google.com/storage/docs/json_api/v1/objects/insert)
and [GCS get](https://docs.cloud.google.com/storage/docs/json_api/v1/objects/get).
