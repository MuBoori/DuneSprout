# Qualified PostgreSQL driver

Derived from `caqti-driver-postgresql` 3.1.0, copyright Petter A. Urkedal and contributors, under LGPL-3.0-or-later WITH LGPL-3.0-linking-exception. Original notices and license texts are retained. The checked-in `postgresql_conv.ml` starts with Dune’s source-location directive `# 1 "shared/postgresql_conv.ml"`. All subsequent bytes match the archive’s `shared/postgresql_conv.ml`.

Source release: https://github.com/paurkedal/ocaml-caqti/releases/download/v3.1.0/caqti-v3.1.0.tbz

Archive SHA-256: `43cfd7d41627be269449d1f17c4962876d2b383d12fe8c0574e0e07aa3d95243`.

`upstream.patch` records our changes. The framework links this driver, not the unmodified upstream driver. There is no automatic reconnect/replay, especially during COMMIT. Exception/cancellation cleanup closes the native connection without another network operation. Connect starts asynchronously; query output uses nonblocking flush/poll. Failed initialization closes its connection. Native driver diagnostics are disabled so connection information and bound values cannot reach application logs through this adapter.

The driver registers the private `framework-postgresql` scheme and accepts only a single explicit absolute Unix-socket endpoint. It supplies libpq's host address, port, startup options and credentials explicitly and rejects ambient service configuration before calling libpq. With no password in the URL, libpq receives neither an ambient password nor a usable password-file path. Required fields reject SQL NULL and optional fields continue to decode it as `None`.

The driver obtains a typed `Unix.file_descr` from the pinned binding’s `socket_descr` accessor for connection polling, flushing and COPY readiness. The compiler-artifact test checks the driver for `Obj.magic` calls. The native libpq binding remains a trusted boundary. Ordinary application code remains forbidden from using either API. Support is qualified on the tested Unix platforms; a new platform or upstream version requires review. DNS resolution and native library internals can still block cooperatively scheduled execution; an OS process boundary is needed for hard deadlines.

`test/test_postgres.ml` covers killed backends during commit, cancellation during lock waits, rollback, bounded data and pool recovery. `test/test_native_endpoint.ml` covers endpoint validation, ambient libpq settings and SQL NULL decoding against an isolated local cluster. No COPY/enum/custom raw-query API is exposed by the framework application facade. Upstream Caqti interfaces remain pinned because the driver uses private APIs.

## Verify the driver source

The offline `@test/driver_provenance` check runs as part of `@test/ci_smoke`.
It reverses the distributed patch on
temporary copies of the implementation and interface, then compares
both originals, the conversion source and all three notices with the
SHA-256 digests from the 3.1.0 archive. The patch includes the explicit
UTF-8 client encoding. A change to the driver must update the patch too.

To check the six reference digests against the release archive itself,
run the following from the repository root with a local copy of the
archive linked above.

```sh
python3 -IB test/test_driver_provenance.py lib/postgresql_driver --archive /path/to/caqti-v3.1.0.tbz
```

The tool verifies the archive digest before reading members. Review the
upstream release and its provenance independently when changing the pin.

## PostgreSQL binding dependency

The driver requires the repository's opam revision `postgresql.5.4.0+framework1`. The source is the upstream postgresql-ocaml 5.4.0 release at `2016e29dbed31a7fb3da80838e2ed3c31f5ec4d1`, with archive SHA-256 `ce4248be9b09a6a04a6ba09ef6009c699ee996ec9a2ba5755bc252e5045fc6c0`. Its upstream attribution and LGPL-2.1-or-later with OCaml linking exception remain in the recipe and source.

The patch changes the existing six-argument asynchronous send bytecode adapter to receive the interpreter's argument vector and box the native integer result once. The revision-specific entry name lets the bytecode loader reject a stale shared stub. The native primitive and public OCaml interface retain their original names and types. The Dune marker has no OCaml module or value and lets direct and staged driver builds require the repaired dependency. [Overlay recipe and patch](../../config/opam-repository/packages/postgresql/postgresql.5.4.0+framework1/) · [Installation](../../docs/development.md#new-checkout) · [OCaml C interface](https://ocaml.org/manual/5.5/intfc.html).
