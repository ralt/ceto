---
---
# Reusing cloud-storage clients

Ceto targets Amazon S3, Azure Blob Storage and Google Cloud Storage (GCS).
Drakma and pinned, patched ZS3 are approved runtime dependencies. The
[S3 adapter](s3.md) now uses the SDK. The evaluation below was performed in an
isolated environment before that adoption; its own manifest and lock are retained.

## S3: reuse ZS3 with a reviewed patch

**Recommendation:** use ZS3 as the S3 building block, with the tested patch and
an adapter that owns Ceto's bounds, conditional-publication rules and error mapping.
Do not use the unmodified convenience functions for storage-engine reads.

The evaluation pins [xach/zs3 at afa0ad9](https://github.com/xach/zs3/tree/afa0ad9f0f3d16facb07ae00a7f2271ba4a9f073).
ZS3 already supplies signing, request construction, credential generics, ranges
and S3 error interpretation. Its dependencies include Drakma, Ironclad, PURI,
cl-base64, Alexandria and CXML. This avoids owning another S3 signer and XML error
parser. It does not provide a complete modern AWS credential-provider chain;
Ceto's credential integration still needs explicit design.

The [evaluation](https://github.com/ralt/ceto/tree/main/evaluations/zs3) compares original and patched SDKs.
A local HTTP proxy forwards normal requests to Moto; all HTTPS tunnels terminate
at a local TLS fixture. No connection reaches AWS. Results on Debian SBCL 2.5.2:

| Behaviour | Original SDK | Evaluated patch/configuration |
| --- | --- | --- |
| Binary PUT/GET and ranges | Passed | Passed |
| Conditional PUT convenience API | Arguments absent | Create-if-absent, matching replace and stale rejection passed |
| Eight concurrent conditional creates | Not available through that API | Exactly one winner |
| Server declares eight bytes but sends four | Returned eight bytes, four of them zeros | Signalled EOF |
| Server declares a 1 GiB body | Requested a 1 GiB allocation, intercepted by the test | Rejected before allocating the body |
| GET returns a response stream with `Connection: close` | Returned a closed stream | Caller receives an open stream and owns closing it |
| 65,596-byte PUT error with a 4 KiB cap | Not bounded by the initial GET-only patch | Rejected before error XML buffering by the final patch |
| TLS peer with a self-signed certificate | Accepted with default verification disabled | Rejected; explicit trust succeeds, wrong hostname fails |
| Read stalled at the local fixture | No configurable SDK timeout tested | One-second timeout fired at about one second |
| Custom path-style endpoint | Needs an explicit SDK extension | Binary and conditional operations passed |

The short-read and closed-stream results are correctness/lifetime bugs.
The allocation cap and conditional PUT arguments are missing facilities; disabled
TLS verification is an unsafe default for this application. These are distinct
findings, rather than a claim that the SDK cannot be reused.

The [initial evaluation patch](https://github.com/ralt/ceto/blob/a1c7dea/evaluations/zs3/zs3.patch)
added 67 lines and removed 12 across four SDK files. It adds conditional PUT arguments, response limits and exact
reads, returned-stream ownership, explicit TLS/timeout controls and path-style
custom endpoints. It retains the SDK's signing and protocol implementation.
With a response cap enabled, unknown-length responses fail closed; accepting
bounded chunked responses would need more work. The [runtime patch](https://github.com/ralt/ceto/blob/main/patches/zs3.patch) also adds redirect control and an opt-in
conditional-GET error path that preserves the HTTP status. It is applied to
Ceto's project-local dependency source and has not been published upstream.

## Integration rules remain Ceto's responsibility

- Disable the SDK's automatic retries for mutations. In the fixture, a PUT
  committed and received an injected HTTP 500 instead of success; the default
  retry then received a precondition conflict from the already-created object.
  A dropped successful reply also produced an error with the object committed.
  Reconcile ambiguous outcomes using immutable identity and the authoritative
  head, preserving the existing owner protocol. Do not equate errors with an
  operation having made no changes.
- ZS3's conditional GET returns NIL plus headers on a failed precondition.
  Ceto enables the patched error path and validates HTTP status before
  translating it. It must not interpret NIL as a missing object or unallocated range.
- Set independent body and concurrency limits. A body cap does not establish a
  hard RSS limit, bound all HTTP header/XML parser overhead, or prove GC latency.
- Require certificate verification and known endpoints. Redirect policy needs
  explicit handling: the SDK's redirect loop is separate from its backoff counter.
  Zero backoff alone does not disable redirects.
- Keep provider versions opaque. S3 ETags are neither a portable checksum nor a
  universal monotonic version. Ceto owns unique publication identities and the
  dependencies that make a remote head recoverable.

The SDK retry controls were verified: four attempts with the default retry count,
one with zero retries, and two for commit-then-error followed by conflict. No
Ceto remote recovery or durable provider publication is implemented by this probe.

## Azure and GCS

[Runtime adapters](cloud-adapters.md) now use Drakma and Ironclad, reusing
cl-base64 for Azure authentication and approved YASON for GCS JSON metadata.
The main ASDF runtime loads them all. Azure uses ETags; GCS uses native generation
preconditions through its JSON API. Local emulator/fault/TLS tests are recorded
in [validation](../notes/validation-evidence.md#azure-and-gcs-adapters). The survey below explains
why the older full SDK candidates were not adopted.

The source survey found [cl-azure](https://github.com/RobBlackwell/cl-azure), whose
README calls it an incomplete proof of concept, and
[KoAzBlob](https://github.com/kkazuo/koazblob), which describes very basic support.
Both reuse HTTP/crypto/XML libraries; their ordinary GET paths buffer complete
responses. KoAzBlob accepts extra headers suitable for conditional operations,
but neither is established here as a maintained, bounded storage-engine client.
They were inspected, not installed or tested. Drakma remains the approved common
HTTP building block; this is not a decision to implement unrelated SDK features.

For AWS, [Pira](https://github.com/fukamachi/pira) has generated conditional PUT
fields and streaming support, but labels itself alpha and adds Smithy, Dexador
and a broader SDK stack. [aws-sdk-lisp](https://github.com/pokepay/aws-sdk-lisp)
is another alpha SDK. Their source was reviewed; neither was executed in this
evaluation. Missing convenience arguments in ZS3 alone were not grounds to
reject it without evaluating a small extension.

No convincing maintained Common Lisp GCS object-storage SDK was found in the
Quicklisp catalog and repository/source survey. This is not proof that none
exists. Grout handles old Google ClientLogin/GData authentication rather than
Cloud Storage; the Quickdocs GCS uploader examined invokes `gsutil` from shell.

GCS needs its own adapter semantics. Its
[XML API generation preconditions](https://cloud.google.com/storage/docs/xml-api/reference-headers#xgoogifgenerationmatch)
support create-if-absent with generation zero and conditional operations with an
existing generation. Preserve that generation token rather than assuming S3's
ETag contract applies to every provider. The runtime now takes explicit bearer-token callbacks. Credential discovery and
refresh remain the callback's responsibility; live-provider validation remains
unperformed.

## Evidence and scope

Final report:
`artifacts/evaluation/zs3-20261204/runs/c033d795ac4042ae8da90acaac9b64c6/report.json`.
It records the SDK/source provenance, original behaviour, patched results,
request counts and independent reference. All **41 captured request signatures
matched botocore's S3SigV4Auth**, including ranges and conditional headers. Moto
does not validate S3 signatures, so this is a separate reference check, not live
AWS authentication or authorization evidence.

Successful fixture IDs were cleaned. Earlier failed fixtures and logs are
retained locally. The original evaluation did not change application code or dependencies. The
subsequent [adapter validation](../notes/validation-evidence.md#s3-adapter) covers the adopted SDK
and Ceto integration.
No live cloud, Ceph, kernel-device or storage-engine performance test was performed.
