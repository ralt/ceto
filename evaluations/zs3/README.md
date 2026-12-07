# Isolated ZS3 evaluation

This evaluates reuse of ZS3 for Ceto's S3 adapter. It is not part of Ceto's runtime
or normal test systems. Drakma and patched ZS3 are now approved runtime dependencies. This evaluator
still uses a separate environment and does not modify application `qlfile`,
`qlfile.lock`, `.qlot/` or global Quicklisp.

ZS3 is pinned to `afa0ad9f0f3d16facb07ae00a7f2271ba4a9f073`.
The evaluation uses Quicklisp `2024-10-12`, Drakma 2.0.10, Ironclad 0.61,
CXML `20200610-git` and CL+SSL `20231021-git`. The evaluation has its own manifest
and lock. ZS3 source and patch context retain the upstream BSD terms in
[ZS3-LICENSE](../../patches/ZS3-LICENSE); evaluation scripts are GPL-3.0-only.

From the repository root, after the normal `./scripts/deps.sh install`:

```sh
mkdir -p artifacts/evaluation/.zs3-env
cp evaluations/zs3/qlfile evaluations/zs3/qlfile.lock artifacts/evaluation/.zs3-env/
export XDG_CACHE_HOME="$PWD/artifacts/evaluation/.zs3-cache"
(
  cd artifacts/evaluation/.zs3-env
  ../../.tools/qlot-1.8.4/bin/qlot install --no-cache
)
sbcl --noinform --no-sysinit --no-userinit --disable-debugger \
  --script evaluations/zs3/install.lisp
docker compose up -d s3mock
python3 evaluations/zs3/run.py
```

The install step resolves SDK dependencies only in the isolated environment.
The harness uses Python's standard library and OpenSSL CLI. Its independent
signature reference uses botocore already present in the Moto container; no
additional host Python library is installed. No real cloud credentials are used.
All test HTTP connections and HTTPS tunnels terminate on localhost.

`prepare.py` copies the pinned SDK into an ignored directory and generates
[the SDK patch](../../patches/zs3.patch). Installed source is not edited. A fresh worker first loads
the original SDK; the patched worker additionally loads the four modified source
files. Neither changes the application environment. The patch currently adds:

- Conditional PUT arguments, including `put-vector` forwarding, and opt-in
  conditional-GET errors that retain HTTP status.
- Path-style custom endpoints, certificate verification/CA controls and a
  connection/read timeout passed through to Drakma. Ceto also disables SDK redirects
  through the added policy switch.
- An optional body-size cap, checked before allocation and before error XML
  buffering. With a cap enabled, unknown-length responses fail closed.
- Exact reads and explicit transfer of ownership for returned response streams.

The cap covers body buffers, not a measured hard bound on HTTP header allocation,
XML parser overhead or process RSS. All normal provider operations still need an
adapter with explicit concurrency limits and conservative exception mapping.

`run.py` compares the original and modified SDK using real Moto objects and
local short-read, oversized-response, retry, lost-reply and TLS fixtures. Original
unsafe behaviour is recorded as an observation; the patched cases assert the
required outcome. A synthetic 1 GiB allocation request is intercepted before any
large buffer is created. This does not allocate a 1 GiB fixture.

Reports, logs, test certificates and failed fixtures remain under
`artifacts/evaluation/zs3-20261204/runs/`. Test private keys stay ignored.
Successful cleanup removes only the exact bucket/key IDs created by that run.
Failed runs retain their remote objects. Moto is in-memory: export those exact
failed fixtures before stopping/restarting it if they need to survive.

See [the evaluation decision](../../docs/storage-sdks.md) for results, limitations
and remaining integration work. No upstream issue, pull request or fork has been
published; the patch is available for review here first.
