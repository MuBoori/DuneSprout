# Production qualification baseline

**30 December 2026 · Ubuntu x86-64 and macOS arm64 · development preview**

The public source snapshot was `f3e13a596fdecc91b32cd3e0cc70b07a9a4b2ffa`.
The first public import is `6d6be5fac399f6e0e4728453603d72d6152b05f4`.
The compatibility harness was committed at
`ff307271b57adf7972033590a52c5996686dd773`. The local checks used
OCaml 5.5.2, Dune 3.25.0, OpenSSL 3.5.10 and
PostgreSQL 15.20. Follow [development setup](../development.md) for the
toolchain, private switch and environment variables. All databases in
these checks were disposable. Production listeners remain disabled.

## Hosted Linux installation

[Clean Linux install, run 52753618765](https://github.com/MuBoori/DuneSprout/actions/runs/52753618765)
passed on public commit `f3e13a5` in 11 minutes 43 seconds. GitHub Actions
built the source archive without cache in an Ubuntu 24.04 x86-64 container.
The job verified both plain and authenticated starters in development
and release. The CLI exercised policy, discovery, HTTP, jobs and disposable
PostgreSQL 15.20. It ran independently of the full framework workflow.

The SHA-256 of the uncompressed Git archive matched the local result.
Reproduce it from a full checkout using the exact commit.

```sh
git archive --format=tar f3e13a596fdecc91b32cd3e0cc70b07a9a4b2ffa | shasum -a 256
# b72b7546a4ff08cd2d98ab94a12b573ceb23ef13e5f66f3721c091fa309fe895
```

This run predates the compatibility harness changes. It does not qualify
the full Linux and macOS matrix or establish reproducibility of binaries.

## Dependency checks

The two scanner regression suites passed 13 and 8 tests respectively.
The OpenSSL scan returned exit 1 after reading 320 records from
[upstream metadata](https://github.com/openssl/release-metadata/commit/ae32a7c6cef005fea95b18cceeb0a02b2258d0be).
It reported six matches against the pinned version. These are source-version
matches. The audit does not determine which application paths are affected.
The PostgreSQL source scan reported zero matches across 99 advisory boundaries.

Run the checks separately so an OpenSSL finding does not hide the PostgreSQL
result. The live scans fetch current metadata, so results can change.

```sh
python3 -B test/test_openssl_advisories.py
python3 -B test/test_postgresql_advisories.py
python3 -B scripts/postgresql_advisories.py
python3 -B scripts/openssl_advisories.py
```

Keep the failing advisory check in effect. Follow the
[dependency audit](../dependency-audit.md) and repeat all affected checks
after updating the native stack.

## Transport and discovery

The public snapshot passed the following release-profile checks locally.

```sh
export EIO_BACKEND=posix
opam exec --root .opam-root --switch . -- dune build --root . --profile release --force -j 3 \
  @test/discovery @test/http_pq/qualification @test/http_pq/typed_dispatch \
  @test/http_pq/listener @test/http_pq/operator @test/pq_rate_limit/qualification
```

The fixed-profile test peer completed a mutual exchange. The suite exercised
expiry, identity mismatches, a disallowed extra certificate, request deadlines,
enrollment changes, bounded connection slots, cancellation and PostgreSQL
quotas. The [controlled-client record](pq-http-preview.md) explains the
remaining client-side trust gap. No deployed ingress or authenticated form
submission was tested by this suite.

## Local framework suites

Two clean local checkouts of `ff30727` passed discovery, both builds
and both forced test suites. The development and release builds used
separate output trees. The following commands reproduce those checks
sequentially with a local switch.

```sh
export EIO_BACKEND=posix
opam exec --root .opam-root --switch . -- dune build --root . -j 4 @test/discovery
for profile in dev release; do
  opam exec --root .opam-root --switch . -- dune build --root . -j 4 --profile "$profile" @all || exit 1
  opam exec --root .opam-root --switch . -- dune runtest --root . -j 4 --profile "$profile" --force || exit 1
done
```

## Public source compatibility

Both installed checks failed before building in the original public clone
because four historical pins were unavailable. The
[public compatibility procedure](../continuous-integration.md#public-compatibility-checks)
compares two full source archives. It keeps pre-import checks available
separately with `--historical`. They still refuse missing pins.

The first pass compared the import with `f3e13a5`. A second pass from a
clean checkout compared it with `ff30727`. Both runs gave the same results.
The provenance tests also rejected a missing, abbreviated, unrelated or
identical baseline and verified that dirty files and Git replacement objects
could not change the source pair.

- The view extension built and rendered with the same source digest
  `631e36787061869d856034399f840049dda51282aecf5815f30854cc9905a075`
  under both revisions. Both starters rejected unreviewed changes to
  pinned build inputs and undeclared dependencies.
- A separate installation of the first public import supplied all three
  worker probes. Eight scenarios ran in native and bytecode modes against
  16 disposable PostgreSQL clusters. The routing probes could claim work
  for their own registration and ignored the other kind of work sharing
  its logical identity.
- The queue implementation did not change between the two public snapshots.
  This exercise establishes a reproducible starting point for future
  changes. It provides no evidence for older pre-routing binaries, an
  upgrade between supported releases or a production recovery time.

## Outstanding evidence

The [production roadmap](../release-plan.md) tracks the supported client,
production bootstrap, recovery, performance and independent review work.
A complete hosted matrix, a deliberate failed-check merge refusal and
private report delivery still require separate verification.
