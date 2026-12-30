# Host test baseline, 2026-12-06

Commit under test: `6fb5ef6` (clean tree). This records pre-existing failures of
`dune runtest --force` on this host, so later work can gate on this exact set.

## Host

- macOS 26.6.2 (Darwin 25.6.0, build 25G83), arm64
- OCaml 5.5.2, dune 3.25.0, cmdliner 2.1.2, alcotest 1.10.2, Python 3.14.3
- PostgreSQL 15.20 (`.postgres/install`), OpenSSL 3.5.10 (`.postgres/openssl`)
- Interactive shell with `TERM=xterm-256color`, `NO_COLOR` unset
- Checkout path `/Volumes/Example/DuneSprout`; `/Volumes/Example` is mode 0775

## Failure set (identical under dev and release)

`dune runtest --force` exits 1 and `dune runtest --profile release --force` exits 1.
The same four families fail in both profiles. No other failure appears in either.

| # | Test | First error |
|---|------|-------------|
| 1 | `test/dune:251` `test_crypto_pq.exe`, alcotest `fixed profiles` / `signing seed and bidirectional PQ...` (runs `test/test_crypto_pq_cli.py`) | `FileNotFoundError: [Errno 2] No such file or directory: '/usr/lib/libcrypto.46.dylib'` |
| 2 | `test/test_cli_command.ml:193`, alcotest `Cmdliner` / `renaming changes registration and metadata` | `FAIL Cmdliner reports the unknown former name` (Expected `true`, received `false`) |
| 3 | `test/v5_reader_floor/qualify.py` via `client.exe boot approved 4` | `Fatal error: exception Failure("retained fixture failed to drain")`, exit status 2 |
| 4 | `test/test_discovery.py` `DiscoveryTests.test_fixture_rename_changes_metadata_and_actual_registration` (`mode=None` and `mode='rename'`), and `test_registration_help_and_parser_results` (`args=('missing-command', '--json')`) | `AssertionError: b"unknown command 'fixture:renamed'" not found in b'Usage: ...\x1b[01m...'` |

Release also prints the existing `caqti_unstable` alert at
`lib/postgresql_driver/framework_pg_driver.ml:46`; it is a warning, not a failure.

## Causes

1. Crypto PQ CLI provenance. The CLI under test is the pinned
   `.postgres/openssl/bin/openssl` (OpenSSL 3.5.10). Its `otool -L` lists only the pinned
   `libssl.3.dylib`, `libcrypto.3.dylib` and `libSystem`. On this macOS, dyld maps
   `/usr/lib/libcrypto.46.dylib` (LibreSSL) into every process through the libSystem
   dependency chain (BackgroundTaskManagement, then libcurl, then libcrypto.46). A
   minimal C program linking only libSystem shows the same two images. The file is only in
   the dyld shared cache, so the test's `Path.resolve(strict=True)` raises. Even without
   the exception the set comparison would fail, because the test counts any `libcrypto.*`
   image. This is a test-harness assumption that does not hold on Darwin 25, not a
   framework cryptography leak.
2. Cmdliner unknown name. Cmdliner 2.1.2 styles its error text with ANSI escapes when
   `TERM` is not `dumb` and `NO_COLOR` is unset, so the test's `contains "unknown command 'probe'"`
   does not match `unknown command <bold>probe</bold>. Must be ...`. With `TERM=dumb`,
   `NO_COLOR=1` or `TERM` unset, `test_cli_command.exe` passes (7 of 7).
3. v5 reader floor. `Operator.trusted_directories` (`lib/db_pq/operator.ml.in`) rejects any
   ancestor of the helper that is group or world writable. `/Volumes/Example` is 0775, so
   `with_configured_operator` returns `Error Invalid`, which the fixture reports as
   "failed to drain". With the build directory moved
   (`DUNE_BUILD_DIR=<scratch>/alt-build dune build @test/v5_reader_floor --force`) the alias passes.
   This guard is a security check and must not be relaxed.
4. Discovery. Same cause as 2: ANSI-styled Cmdliner error text. `TERM=dumb NO_COLOR=1 dune build @test/discovery --force`
   passes (41 tests).

## Gate for subsequent tasks

This exact failure set and no other.

## Gate used by subsequent work

Later gates on this host export `NO_COLOR=1`, a terminal-styling setting that Cmdliner 2.1.2 honours; it changes no test. With it, families 2 and 4 pass. The remaining pre-existing set is family 1 (Darwin 25 dyld shared-cache LibreSSL image counted by the CLI provenance check) and family 3 (the operator's group-writable-ancestor guard rejecting `/Volumes/Example`, mode 0775). Both guards are deliberate and are not relaxed; fixing family 1's test or the volume permission is separate, approved work.
