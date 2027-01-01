# Development

## Toolchain

The locally tested stack is OCaml **5.5.2**, Dune **3.25.0**, opam **2.6.1**, Eio **1.6**, Cohttp Eio **6.3.0**, and TyXML **5.0.0** on macOS ARM64. Caqti/Caqti-Eio 3.1.0, the vendored Caqti PostgreSQL driver, the repaired postgresql-ocaml revision `5.4.0+framework1`, Digestif 1.4.2 and Yojson 3.0.0 support persistence and the CLI. Python 3 runs compiler, socket and PostgreSQL fixtures. The policy checker uses `compiler-libs`, so changing the OCaml compiler requires a deliberate checker update and regression run. [Binding provenance](../lib/postgresql_driver/README.md).

The opam manifests pin the compiler and transport/rendering dependencies. `dependencies.opam.export` captures the installed dependency versions, package definitions, and source checksums. It was exported from a system-compiler switch on macOS; it is evidence of the tested environment, not a portable cross-platform lock or a dependency audit. It excludes the framework's own uninstalled development packages. The full workflow solves transitive dependencies from the manifests; a portable frozen build and provenance attestation remain release gates.

## New checkout

Install opam, Python 3.12 or later, a C toolchain, GNU Make, Perl, patch, curl and pkg-config. From the repository root, build the pinned OpenSSL, PostgreSQL and Argon2 sources into workspace-local prefixes before installing the OCaml dependencies.

```sh
python3 scripts/provision_native.py
export FRAMEWORK_OPENSSL_PREFIX="$PWD/.postgres/openssl"
export FRAMEWORK_ARGON2_PREFIX="$PWD/.postgres/argon2"
export PG_BINDIR="$PWD/.postgres/install/bin"
export PKG_CONFIG_PATH="$PWD/.postgres/install/lib/pkgconfig:$PWD/.postgres/openssl/lib/pkgconfig"
export PATH="$PG_BINDIR:$PATH"
export OPAMROOT="$PWD/.opam-root"
opam init --bare --no-setup --yes
opam switch create . ocaml-base-compiler.5.5.2 --no-install --yes
opam repository add framework-local ./config/opam-repository --this-switch --rank=1
(
  if [ "$(uname -s)" = Darwin ]; then
    . ./scripts/macos-libpq.sh || exit 1
    sh test/test_macos_libpq.sh || exit 1
  fi
  opam install . --deps-only --with-test --yes
)
if [ "$(uname -s)" = Darwin ]; then
  opam exec -- sh scripts/ci/check-macos-libpq.sh
fi
opam exec -- dune build @all
opam exec -- dune runtest --force
FRAMEWORK_ENV=development opam exec -- dune exec framework-demo -- serve --port 8080
```

On macOS the [opam Homebrew helper](https://github.com/ocaml/opam-repository/commit/b5b39fec79b1333240ccf86dfeb59598a74f2d0e)
can put a different libpq first during dependency installation. Use pkgconf
and a checkout path containing only letters, digits, underscores, dots, slashes
and hyphens. The helper selects the provisioned path even when Dune clears
the environment for a query. It does not change Homebrew or
the global switch. Stop if the linkage check fails. For a switch built with
the wrong client, repeat the subshell with `opam reinstall postgresql` in
place of the install command, then verify the linkage and rebuild consumers.
Repeat the [final demo checks](dependency-audit.md#verify-the-native-sources)
in both profiles. A previously linked executable can still select the
earlier client even after the switch passes the stub check.

On Linux, provision native dependencies before installing the OCaml `postgresql` binding. The provisioner adds the final libpq directory to the linker flags in `libpq.pc`. This lets programs load the pinned library even when a child process clears `LD_LIBRARY_PATH`. If you have an older Linux installation, provision fresh prefixes and rebuild the binding against the new pkg-config metadata. The crypto executables also carry runtime search paths for their qualified OpenSSL and Argon2 libraries.

For a checkout using stock OpenSSL 3.5.10, [rebuild in a new native prefix](dependency-audit.md#upgrade-an-existing-checkout) before building the framework.

For an existing checkout with qualified OpenSSL and PostgreSQL prefixes, run `python3 scripts/provision_native.py --argon2-only` to add Argon2 under `.postgres/argon2`. To use cached sources, pass `--source-dir` with the directory containing the pinned archives. Dune discovers the workspace-local crypto prefixes when the corresponding prefix variables are unset.

The cryptography guide covers the runnable example and recovery from interrupted provisioning. [Cryptography](cryptography.md).

Keep opam's build sandbox enabled on new machines. The existing local setup has opam sandboxing disabled for environment compatibility; it is not a production build environment. No shell profile modification is needed. An existing system compiler at exactly 5.5.2 can instead use `ocaml-system.5.5.2` when creating the switch.

For the existing checkout, use `--root .opam-root --switch .` with each opam command, as shown in the README. In restricted Codex environments, Dune and loopback tests may require execution permission because Dune uses a local socket.

The local overlay retains the upstream opam repository for other packages. Select this same overlay before installing `framework-db` in an independent switch. Opam requires the exact repaired revision, and Dune requires its empty ABI marker even on a direct build of this checkout.

For an existing local switch with the qualified native prefix, review the plan before applying it. The expected changes are the PostgreSQL binding upgrade and any reverse-dependency rebuilds at their existing versions.

```sh
export PG_BINDIR="$PWD/.postgres/install/bin"
export PKG_CONFIG_PATH="$PWD/.postgres/install/lib/pkgconfig:$PWD/.postgres/openssl/lib/pkgconfig"
export PATH="$PG_BINDIR:$PATH"
opam repository add --root .opam-root --switch . framework-local ./config/opam-repository --this-switch --rank=1
opam install --root .opam-root --switch . --show-actions postgresql.5.4.0+framework1
opam install --root .opam-root --switch . postgresql.5.4.0+framework1
```

## Verification

```sh
opam exec -- dune runtest --force
opam exec -- dune build --profile release @all
opam exec -- dune runtest --profile release --force
opam exec -- dune exec framework-demo -- routes
opam exec -- dune exec framework-policy -- --build-root _build/default \
  _build/default/examples/demo/controllers/.demo_controllers.objs/byte/demo_controllers__App.cmt
```

The test alias also checks the demo application artifact. The checker resolves compiler paths using the original compiled interfaces and import digests; `--build-root` remaps relative interface paths when Dune records a virtual build directory. Missing interfaces fail closed. The server bootstrap is a trusted adapter and is intentionally outside that application check. The gate discovers each flat ordinary helper and checks its source digest, CMT and visible interface directories. Each supported consumer must set `(implicit_transitive_deps false)` in its own project. Dune can defer checking module aliases even when the owner CMI is hidden. The demo gates its executable link, `@all` and `@runtest` on an independent signature-inference pass with normal alias tracking for each ordinary implementation and interface. It verifies the exact wrapper and ordinary CMIs and scans each ordinary CMT. Adopt equivalent checks when consuming installed packages.

PostgreSQL tests create disposable private clusters rather than using ambient database URLs; no integration suite is silently skipped. They cover query/DDL safety, role boundaries, transaction and cancellation recovery, history drift, migration locks, repository composition and CLI generation/guards. Tests also exercise validation, HTML escaping, route policy denial, generic error responses, compiler restrictions, and real loopback requests. Compile-failure fixtures reject raw-string links, block nodes inside paragraphs, and routes without access declarations. The transport tests cover timeouts, duplicate framing headers, excessive headers/bodies, malformed chunks, and server survival after invalid clients.

See [continuous integration](continuous-integration.md) for the clean Linux pull request check and the full Linux and macOS matrix on main, version tags and manual dispatch. Local evidence includes macOS ARM64 and separate Debian ARM64 snapshots with the Eio POSIX backend. [Crypto qualification](verification/crypto-provider-2026-12-04.md). The typed HTTP router, compiler gate, installed Kit and final policy fixes have separate revision-specific evidence. [HTTP qualification](verification/typed-http-2026-12-04.md).

### Suites on Linux in local containers

`scripts/linux_tests.py` runs dune, or the process guard's own Linux cases, for a committed revision in throwaway containers of a local Docker engine. Someone has to start it: no CI runs it and no alias starts a container, so it gives no CI coverage. Its result says something only about the revision, profile, backend and filter that the run printed.

```sh
python3 -B scripts/linux_tests.py suites --native-volume "$NATIVE" --stage-volume "$STAGE" --pq-volume "$PQ" \
  --profile dev --profile release --backend posix --backend io-uring -- runtest --force
python3 -B scripts/linux_tests.py guard
```

It needs these, checks only that they exist, and refuses with exit status 3 when one is missing. It never pulls, builds or changes them:

| Input | Content |
|---|---|
| `--image` (default `buildpack-deps:trixie`) | A local image with a C compiler, `tar`, `ps` and Python 3.11 or later. `guard` needs nothing else |
| `--stage-volume` | The opam root and the OCaml toolchain, as `build_stage.py` leaves them (next section) |
| `--pq-volume` | The Linux native build of `test/pq_containers/build_native.py`, which the stage links to |
| `--native-volume` | The prefixes `install` (PostgreSQL 15), `openssl` and `argon2` that `scripts/provision_native.py` makes, built on Linux at `/work/src/.postgres` |

The containers have no network and no bind mount, and the three volumes are mounted read-only. The source goes in as a `git archive` stream, so uncommitted changes are not tested. The tests run without any capability and as an ordinary user, whom a short first container with `CHOWN` gives the new work volume: `--user root` and `--user root-chown` are for the cases that only root can judge. `--seccomp` is `unconfined` for `suites` unless you choose `default`, because Docker's default filter refuses io_uring. `guard` always runs under both, and without `no-new-privileges`, which would hide whether the guard sets it. The script removes only the containers and the work volume that carry its own run's label, also when it is stopped by `SIGINT`, `SIGTERM` or the end of its terminal (`SIGHUP`, unless it runs under `nohup`); `SIGKILL` leaves them, and the containers then end after `--seconds`. Each result line holds the dune arguments. It exits 1 when any run failed, and also when it could not list or remove what it made, which it then names. `GIT_*` variables of the caller are not used.

### Linux container stage

The private two-host PostgreSQL work needs a Linux ARM64 build of the framework. `test/pq_containers/build_stage.py` builds it in an engine volume and is never part of an alias. Run it explicitly with an exact, committed revision and one profile, `dev` or `release`. Pass the verified toolchain directories, the opam release key and the opam binary's signature. Each pinned file is checked by SHA-256, and by SHA-512 where one is published. The opam signature is checked against fingerprint `92C526AE50DF39470EB2911BED4CF1CA67CBAA92` in a throwaway GnuPG home before the engine is contacted; every GnuPG daemon of that home is stopped with `gpgconf --kill all` afterwards. That key is an RSA-4096 key and the signature uses SHA-256. It only establishes the upstream provenance of the opam binary. It is not a framework cryptographic choice and does not conflict with the framework's no-RSA policy.

The opam release key expires on 2027-02-04. After that date GnuPG reports `EXPKEYSIG` instead of `GOODSIG`. The driver accepts `EXPKEYSIG` only when the `VALIDSIG` fingerprint (signing and primary key) is the pinned one and the signature was made before the key's expiry. It refuses a signature made on or after that date (`opam_signature_after_key_expiry`). When opam publishes a refreshed key, fetch it into a new empty directory, compare its fingerprint with opam's `release/sign.sh`, record its SHA-256 in `artifacts.json` and `build_stage.py`, and verify again.

```sh
FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1 python3 -B -I test/pq_containers/build_stage.py build \
  "$(git rev-parse HEAD)" dev --toolchain "$OPAM_DIR" --toolchain "$OCAML_DIR" --toolchain "$URING_DIR" \
  --key "$KEY_DIR/opam-dev-pubkey.pgp" --signature "$SIG_DIR/opam-2.6.1-arm64-linux.sig" \
  --log "$PRIVATE_DIR/stage-dev.log"
```

The driver copies these inputs into one created container's `/stage-inputs` with `docker cp`; it never bind-mounts host paths:

- the opam 2.6.1 binary;
- the local opam-repository snapshot and download cache. The driver reads each once on the host and checks it before streaming. The snapshot must match `stage_inputs.opam_repository.sha256` in `artifacts.json`. The cache listing must match `stage_inputs.download_cache.listing_sha256`; the listing names every file with its SHA-256 and every link with its target. A mismatch is refused (`opam_snapshot_mismatch`, `download_cache_mismatch`). Links are listed but never streamed;
- the OCaml 5.5.2 and uring 2.15.1 sources, placed in that cache under their SHA-256;
- a `sha256sum` manifest of all of the above.

`git archive` of the revision is not copied: since fix round 7 the driver streams it into the build script's standard input (`docker container start --attach --interactive`), so no archive file exists in the container. Before streaming, the driver refuses a record path that is not a regular file in the archive (`record_not_regular`), since leaving it out would drop a bound link or gitlink, and a copied input that is the archive or a record file (`record_in_inputs`). It passes the build the archive's SHA-256, the SHA-256 of each record file and, since fix round 8, the digest of the tree the build must extract: a sorted listing of every directory, file (with its SHA-256 and whether its owner may execute it) and link (with its target) of the archive minus the record members. These are digests only.

The driver also refuses to run unless its own `build_stage.py` equals the revision's copy (`driver_not_committed`). All of its git calls run with a scrubbed environment, so an inherited `GIT_DIR` or `GIT_WORK_TREE` cannot redirect them. The container has no network, no image pull and 3 GiB of memory. All capabilities are dropped and none is added back. `TAR_OPTIONS=--no-same-owner` stands in for the ownership change that GNU tar would otherwise need. The authorized inputs volume and the sealed native volume are mounted read-only.

Inside the container, the build first checks its own mount table and network, and `lo` must be the only interface. Since fix round 8 every mount must be one of these, by path and filesystem type, as seen in the real build container under the local colima Docker engine:

- the `overlay` root; `proc` at `/proc`; `tmpfs` at `/dev`; `devpts` at `/dev/pts`; `mqueue` at `/dev/mqueue`; `tmpfs` (source `shm`) at `/dev/shm`; `sysfs` at `/sys`; `cgroup2` at `/sys/fs/cgroup`. Each is mounted from its file system's own root;
- the engine's read-only `proc` submounts `/proc/bus`, `/proc/fs`, `/proc/irq`, `/proc/sys` and `/proc/sysrq-trigger`, from the same file system as `/proc`;
- the engine's masks: a read-only `tmpfs` mounted from its own root at `/proc/acpi`, `/proc/asound`, `/proc/scsi`, `/sys/firmware` or `/sys/devices/virtual/powercap`, and the `/dev` tmpfs's `null` at `/proc/interrupts`, `/proc/kcore`, `/proc/keys`, `/proc/latency_stats`, `/proc/sched_debug`, `/proc/timer_list` or `/proc/timer_stats`;
- the read-only inputs volume at `/inputs`, the read-only native volume at `/opt/framework-pq` and the writable stage volume at `/opt/framework-stage`, each an engine volume directory (`…/volumes/NAME/_data`);
- the engine's `/etc/hosts`, `/etc/hostname` and `/etc/resolv.conf`, each from the engine's own container directory (`…/containers/ID/NAME`).

The volumes and the `/etc` files must lie on one device and not on a host share (`virtiofs`, `9p`, NFS, SMB, `sshfs` or any FUSE type). `/`, `/proc`, `/dev`, `/sys` and the three volumes must be present, and a path mounted twice fails. A mount at any other path fails the build, `/dev/home` and `/sys/x` included, as do an extra volume, a writable inputs or native volume, a read-only stage, and a host-directory bind mount at any path. At the paths above, what is compared differs by kind. The engine's base mounts in the first item are compared by file system type, source and root. The `proc` submounts by type (`proc`, read-only), device (that of `/proc`) and root (their own path). The masked directories by type (`tmpfs`, read-only) and root (`/`). The masked files by type (`tmpfs`), device (that of `/dev`) and root (`/null`). The volumes and the `/etc` files are not compared by file system type or source: each fails only when its type is a host share, it is not on the stage volume's device, or its root is not an engine volume directory (`…/volumes/NAME/_data`) or container directory (`…/containers/ID/NAME`); a volume also fails when its read-only flag differs. A mount at `/`, `/proc`, `/dev`, `/dev/pts`, `/dev/mqueue`, `/dev/shm`, `/sys`, `/sys/fs/cgroup` or a masked directory with the expected type, source and root from another device of that type is not told apart, and a masked directory is not checked to be empty. A different engine whose mounts differ is refused, not accepted. The build then checks the copied inputs against their manifest. It reads the archive from standard input once: `tee` feeds the stream to `sha256sum` through a FIFO, which holds no data, and to GNU `tar`, which extracts it with the two record members (below) left out (`--anchored --no-wildcards --exclude=…`). The record files are never written, so nothing is removed. `tar` must exit 0. Standard input is then `/dev/null`, and the stream's SHA-256 must equal the archive's before any build step. The build verifies that neither record path exists, as a file, a directory or a dangling link, and that no record directory (`docs`, `docs/verification`, `test`, `test/pq_containers`) is a link or not a directory. Since fix round 8 it then lists the extracted tree with the image's `python3` and requires the listing's digest to equal the one the driver computed from the archive, so a `tar` that writes only part of the tree, or more, and exits 0 fails the build. It then scans every regular file of the container outside `/proc` and `/sys`, the image, `/dev`, the mounted volumes and the extracted tree included: `/stage-inputs/source.tar` must not exist, no file may have the archive's or a record file's SHA-256, `/stage-inputs` may hold no uncompressed tar, and no uncompressed tar elsewhere may hold a record member or be unreadable. The absence check and the scan run again before dune first runs and after the last build step, before writing the manifest. The tree dune sees is therefore exactly the bound tree, and no build step can read record content in the container. The build then:

1. builds libpq from PostgreSQL 15.20 without OpenSSL and checks that it links neither `libssl` nor `libcrypto`. It then adds `-Wl,-rpath,/opt/framework-stage/libpq/lib` to its `libpq.pc` and sets `PKG_CONFIG_LIBDIR` to that directory alone. The image's own `libpq-dev`, Debian libpq5 17 with OpenSSL and GSSAPI, stays invisible to the postgresql binding. The binding and every executable that links it then carry a RUNPATH to the stage libpq. `LD_LIBRARY_PATH` is never set;
2. creates an opam switch with `ocaml-base-compiler.5.5.2`, the `config/opam-repository` overlay (`postgresql.5.4.0+framework1`) and the exported package set;
3. installs `framework-core`, `framework-db`, `framework-db-pq`, `framework-db-pq-wal` and `framework-db-pq-server` in the requested profile;
4. compiles one planted partial match and one degraded match, and requires both to fail as warning 8 and warning 74 errors;
5. runs `check_router_types.py`, `check_operator_install.py` and `check_driver_install.py` in bytecode and native code;
6. builds the private relay and SQL bridge probes, the operator router probe, the generation probe and the driver probe against the installed packages;
7. runs `ldd` on every probe and tool with no `LD_LIBRARY_PATH`. The five probes, the deployment probe, the WAL receiver and the bytecode stubs `dllpostgresql_stubs.so` must load `libpq.so.5` from `/opt/framework-stage/libpq/lib`. The helper, relay, pack-generation tool and libpq itself must not load libpq from anywhere else. No file may load `libssl`, `libcrypto`, `libk5crypto` or `libgssapi`;
8. sweeps every dynamic ELF object in the stage, named above or not: stub libraries, plugins and the switch's own tools. Each must pass the same `ldd` check, loading no `libssl`, `libcrypto`, `libk5crypto` or `libgssapi` and no libpq outside the stage. Static executables, such as the opam binary, are skipped. An ELF file of unknown class or byte order fails the sweep, and so does a sweep that finds fewer objects than the named ones. A link to a file or a directory whose resolved target is outside the stage also fails it. A link inside the stage is skipped, because its target is swept as the file it resolves to.

The read-only VERIFY repeats steps 7 and 8 before sealing, and checks again that the stage's copy of the source tree holds neither record file. On the stages built in fix rounds 2 and 3, the build's sweep covered 289 dynamic ELF objects in each profile. Before sealing, VERIFY swept 271, because the build tree had been removed by then. No link in those stages left the stage.

Before streaming, the driver checks that the `git archive` it produced holds exactly the revision's tree. Every file and link must carry the tree's object ID and executable bit, and every gitlink must appear as a directory. The driver also refuses, as `archive_not_tree`, any path of the revision that has a `filter`, `text`, `eol`, `crlf`, `ident`, `working-tree-encoding`, `export-ignore` or `export-subst` attribute, set, unset or valued. It reads these the way `git archive` does: from the revision's `.gitattributes`, the checkout's `info/attributes` and `core.attributesFile`. The refusal holds even when the attribute leaves the bytes unchanged.

The resulting volume `fw-pq-stage-<revision[:12]>-<profile>` holds `stage-manifest.json` (schema 4). It records:

- the revision, the SHA-256 of the archive, the source digest and the exclusion list behind it;
- `source_records_absent`, the record files the build removed and found absent. It must equal the exclusion list, in the manifest and in the pin;
- the packages and toolchain versions;
- the libpq digest;
- the digests of the helper, relay, deployment probe, pack-generation tool and the five probes.

The build streams the whole revision and runs dune at its root. A stage is therefore bound to the whole revision tree except the two record files in `stage_manifest.EXCLUDED`, which are written after a stage is built:

- `docs/verification/pq-postgres-private-docker.md`, the verification record;
- `test/pq_containers/artifacts.json`, the pins.

`docs/`, `.github/` and every other path are bound. A link or gitlink at a record path is bound too; only a regular file there is left out. `.internal/` is untracked and ignored, so it is in no revision and the dirty check never lists it (below).

The binder reads dune syntax only as far as it models it. It does not guess beyond that: it refuses the whole tree with `stage_source_unmodelled`, at the build and at preflight, when a dune-family file (`dune`, `dune-file`, `dune.inc`, `dune-project` or `dune-workspace*`) anywhere uses any of the following:

- an `include` or `dynamic_include`, as a stanza or inside `deps`;
- a `chdir`, which re-bases every path below it;
- an `env-vars` value holding anything but letters, digits, `_`, `+` or `-`. A variable that an `env-vars` field sets may not be read with `%{env:…}`. The tree's `(env-vars (OCAMLPARAM _))` passes;
- a string escape other than `\n` and `\"`. This covers `\x2e`, `\047`, `\%`, a backslash-newline continuation and a `"\|` block string. A backslash outside a string, a `#|` block comment, and any character other than printable ASCII, tab or a line end are refused too;
- a `%{…}` form outside this list:
  - a root variable at the start of a word;
  - `ext_obj`, `ext_lib` or `ext_dll` at the end of a word;
  - `target`, `targets`, `deps`, `ocamlc`, `cc`, `system` or a named dependency of the same stanza as a whole word;
  - `%{ocaml_bin}`, alone or followed by `/tool`;
  - `%{env:NAME=}` with an empty default;
  - `dep`, `exe`, `cmi`, `bin`, `lib` or `lib-available` with a literal argument, at the end of a word and after nothing or a `/`. The argument of `bin`, `lib` and `lib-available` may hold no `/` and no `..`, so `%{lib:pkg:../../x}` is refused.

  So `../docs/%{profile}.sexp`, `%{env:P=../docs/x}` and a nested `%{read:…%{…}}` are refused;
- `%{read…:file}` or `(:include file)` outside a flag field (`flags`, `ocamlc_flags`, `ocamlopt_flags`, `link_flags`, `library_flags`, `c_flags`, `cxx_flags` or `c_library_flags`, never inside a rule, `action` or `deps`), or of a committed file. Its contents could name a path, and the binder does not scan them. A rule target, whose own rule is bound, is accepted in a flag field;
- an absolute path, a path that leaves the tree, a glob pattern in a directory part, or a root variable followed by anything but `/` (`%{workspace_root}x`);
- text that does not parse;
- OCaml syntax. Dune 3.25 runs a `dune` file that starts with `(* -*- tuareg -*- *)` as an OCaml program, and an s-expression reader would see only a comment-hidden atom. Such a file is refused, and so is any dune-family file holding `(*` anywhere, in a comment or a string too. None of the tree's 265 dune-family files holds `(*`;
- a stanza that can produce a file and depends on an alias: an `(alias …)` anywhere but as a field of the stanza itself (a rule or `copy_files` attached to an alias), or any `(alias_rec …)`. Building that stanza would run the alias's actions, and the runtest rules of `test/pq_containers` read `artifacts.json`;
- a stanza that can produce a file and names or covers a record file. It names one when an atom holds `pq-postgres-private-docker.md` or `artifacts.json`, in any case, also with its `%{…}` forms removed. It covers one when a path it names is the record, its stem (`artifacts` with `%{ext_obj}`), or a directory between the root and the record, or when a glob, a tree (`source_tree`, `glob_files_rec`, or the install fields `source_trees` and `dirs`), `copy_files`, `subdir` or `include_subdirs` scope holds it. Paths are compared in lower case. An empty string or an empty glob prefix (`*.json`, `{a,b}.json`) names the stanza's own directory, a root variable alone or followed by `/` names the root, and an option word (`--file=…`) names the text after its `=`. A subdir stanza placed by a glob or a variable is refused. Only the root itself as a plain argument of `run` after the program, such as `--build-root ../..` or `--build-root %{workspace_root}`, is not counted: dune hands that word to the program and copies no source file for it. The root as a dependency, a `%{dep:…}`, a copy source, a tree or any other field is counted.

A rule with an alias and no target, output form or mode produces no file. The same holds for the `alias` and `cram` stanzas. These may name the record files: the runtest rules in `test/pq_containers/dune` depend on `artifacts.json`. The stage build and its checkers build only `.install` targets and named executables (the probes and `bin/policy_main.exe`), and no stanza that can produce a file may depend on an alias, so the build runs no alias action.

`test_stage.py` checks a table of every dune field that takes a file, glob, directory or tree (each dependency form, rule targets, locks and promotion, each action that takes a path, the install fields, `copy_files`, the directory stanzas, the executable and library path fields, documentation, env binaries, test, cram and alias), each with every token shape that names or covers a record from the record's own directory, a sibling directory and the root: the exact name in another case, an empty string, `.`, `./`, `..`, root variables alone and with `/`, globs with an empty or a directory prefix, braces, character classes and `**`. Each row is refused, except the alias-only stanzas and the root as a `run` argument. A flat glob over a directory above a record (`../*`, `test/*`) must be refused in a tree field and may be accepted elsewhere. Run through the pinned dune 3.25 in a scratch project, dune accepted 1,704 of the 4,894 rows, 281 of those put a record file into `_build`, and the binder refuses each of the 281. No row the binder accepts put a record there.

A link anywhere in the tree is refused when any of these holds:

- it is named like a dune, opam or `.gitattributes` file;
- it is absolute;
- it resolves, through the tree's own links, outside the tree, to a directory, or to a record file;
- it loops.

The repository's own files pass. Most of the forms in the list above are used somewhere in the tree, and `test_stage.py` checks every dune-family file and link of the checkout it runs from. A new dune file that trips a rule makes every stage refuse until the rule is reviewed.

`stage_manifest.bound_paths(root, revision)` lists the bound paths. The source digest is the SHA-256 over a format line (`framework-stage-source-digest 3`), the exclusion list and one `<mode> <type> <object id> <path>` line per bound entry. Changing the exclusion list changes the digest, and a manifest that records another list is refused.

The volume is sealed like the native volume. The tree listing records every entry's mode, owner and group, and the seal temporaries must be absent. `--record` writes the stage pin, including `source_exclusions`, into `test/pq_containers/artifacts.json`.

`preflight.py` identifies a stage by its `fw-pq-stage-` volume name or its `artifact=stage` label. A caller-supplied `"kind"` can add the stage check but never remove it. Preflight checks a stage as a sealed volume, then compares its manifest with the pin, then binds it to the checkout. It refuses the stage in these cases:

- `HEAD` or the stage revision cannot be read (`stage_revision_unknown`);
- the manifest's exclusion list is not `stage_manifest.EXCLUDED`, the source digest of the stage revision is not the manifest's, or the source digest at `HEAD` is not the manifest's (`stage_revision_mismatch`);
- the working tree differs from `HEAD` in a bound entry (`stage_source_dirty`);
- `HEAD`, the stage revision or the working tree uses a dune construct or link the binder does not model (`stage_source_unmodelled`, above).

The dirty check does not trust the checkout's index, ignore rules or attributes. It works on an empty temporary index with its own temporary object directory. It lists every working-tree file with `git ls-files --others`, first with the ignore rules and then without them. Without them, it skips directories whose names start with `.` or `_`, because dune skips them. Files with such names, like `_x.ml` or `.x.ml`, are still listed. It hashes each regular file as raw bytes (`hash-object --no-filters`) and each link as its target text, writes the tree, and compares that tree's source digest with `HEAD`'s. So these are all refused:

- a skip-worktree or assume-unchanged file;
- a file hidden by `.git/info/exclude` or by an untracked `.gitignore`;
- an ignored `lib/core/_proof.ml`;
- an ignored dune file in a new directory;
- a change that a clean filter, a `text`, `eol` or `ident` attribute, or an encoding would hide from `git status`.

No filter runs. The checkout's own index and object store are never written. A nested repository makes the working tree unreadable (`stage_revision_unknown`).

The dune checks above are defence in depth. Since fix round 6 (spec Amendment 7), the record files are absent from the tree the stage build compiles. Round 6 still copied the whole archive into `/stage-inputs/source.tar`, and the round-6 review built a stage whose generator read `artifacts.json` from that file. Since fix round 7, no copy of record content is readable anywhere in the build container once a build step runs: the archive is streamed and extracted without the record members, and the scan above fails the build otherwise. No dune construct, OCaml-syntax dune file, action, program or environment-driven read can then bring record content into a stage: a construct that needs a record file makes the build fail instead. Run through the pinned dune 3.25, the round-5 review's OCaml-syntax probe installs `artifacts.json` into `framework-core.install` when the records are present, and fails with `No rule found for test/pq_containers/artifacts.json` once they are absent.

The other channels into the build container were audited in fix round 7. The copied inputs are the opam binary, the pinned opam-repository snapshot and download cache, the compiler and uring sources, the package list (from `dependencies.opam.export`), the revision, the build script and their manifest; none derives from a record file. The container has `--network none`, so opam and libpq use only the copied cache and the inputs volume. Its environment holds the image's `PATH` and `TAR_OPTIONS`; its command line holds the profile, the revision, the archive and source digests, the record digests and the extracted tree's digest, and its label a random token. The image, the inputs volume and the native volume hold no record file or repository copy. The engine VM's mount of the host home directory is not mounted into the container.

These residuals remain:

- ignored files inside `.` or `_` directories, such as `_build/` and `.opam-root/`, are not inspected;
- an ignored file outside those directories counts as a change when it lies in a bound place, such as a `.DS_Store` in `lib/` or a `.env` at the root. A checkout that holds one cannot be `READY`;
- the read paths that rounds 3 to 5 listed as residuals are closed by the absence, not by the dune model: an undeclared read by a rule's action (a program opening a path it builds from parts, such as a shell string), an action handed the build root as a `run` argument, a path from the build environment (`%{env:NAME=}`, variables set by `setenv`) and an OCaml-syntax dune file. Each can still run, but no record file and no archive exists in the build container for it to read;
- the scan detects whole-file copies of the archive or a record file and uncompressed tars that hold a record member. It does not search for record fragments inside other files; their absence follows from the stream never being written, not from the scan. A file the build cannot read is counted, not scanned, since no build step can read it either. A bound file equal to a record file fails the build;
- what remains trusted is the host-side production and check of the archive (`git archive` of the revision, `check_archive`, `record_digests`, `extracted_tree_digest`) and the step that makes the build tree: the stream through the engine into standard input, the image's `sh`, `tee`, `sha256sum` and GNU `tar` with its exclusion, the image's `python3` that lists the tree, checks the mounts and runs the scan, the absence checks and the source digest that binds the result to the checkout. A partial or extra extraction is detected by the tree digest; a `tar` that wrote a record and then deleted it is not, and is excluded by trusting GNU `tar`'s exclusion. A fault in that step is not detected by the dune checks;
- `/proc/1/cmdline` of the build container holds the record files' SHA-256 digests, like the archive digest. A build step can read them and put them in a stage. They identify the recorded files but reveal none of their content;
- the scan skips `/proc` and `/sys`. The mount check limits them to the engine's own `proc`, `sysfs`, `cgroup2` and read-only `tmpfs` or `/dev/null` masks (a masked directory is not checked to be empty), so no volume or host share can be mounted there;
- the dune model is closed but not complete. A construct it does not list makes it refuse, and a construct it does list could still name more than it sees. Since the absence, a gap in it can no longer carry a record into a stage; it can still refuse a tree that is safe.

Only a commit that changes nothing but the two record files keeps the stage valid, so the commit that records a stage's pins can be qualified on it. Any other commit needs a rebuild before qualification: a change to `docs/development.md` or any other document, to `.github/`, to the design spec, under `lib/` or `examples/`, a README, a schema, a `.gitattributes` or a dune file anywhere. Write documentation first, build the stages from that commit, then commit only the record files. A rebuild took about 9 to 10 minutes per profile on the local colima engine (2 CPUs, 3 GiB). The offline checks are in `test/pq_containers/test_stage.py`:

- fabricated checkouts for each binding escape and each index trick;
- an archive changed by attributes;
- the record absence checks run under `/bin/sh` on fabricated trees: a record present, a directory, a link or a dangling link at a record path, and every record directory, `docs` and `test` included, as a link or a file;
- the extraction runs under `/bin/sh` with a model of the GNU `tar` call on streamed archives: the records left out and nothing else, a wrong digest, a truncated or empty stream, another archive and a linked `docs`. Since fix round 8 it also runs with a `tar` that exits 2 after the whole tree, one that writes part of the tree and exits 0, one that writes an extra file, and with a tree digest for a changed file, link target or executable bit, or none; standard input, as a pipe or as a regular file that a step could rewind, must be `/dev/null` afterwards and read nothing;
- the scan runs on fabricated roots: an archive at `/stage-inputs/source.tar`, archive or record copies in the image, the extracted tree or the build tree, an uncompressed tar in `/stage-inputs`, a tar holding a record member and an unreadable tar elsewhere, and an archive or record copy in each top-level directory (`/dev`, `/dev/shm`, `/etc`, `/root`, `/home`, `/run`, `/tmp` and the rest). Only `/proc` and `/sys` are skipped;
- the build script itself runs, unchanged up to its first scan, on a fabricated root with the driver's arguments: a record or archive copy in the image, `/tmp`, `/var` or `/dev/shm` stops it before any build step;
- `stage_inputs` refuses an opam binary or compiler source that holds the archive or either record file;
- the container check runs on the real build container's mount table and on fabricated ones: a bind mount, `ext4`, `tmpfs` or `proc` mount at 22 other paths (`/tmp`, `/home`, `/dev/home`, `/sys/x`, `/proc/x` and others), each engine path with another type, device or root, a volume or `/etc` file from a host share, another device or a host path, all volumes and `/etc` files on one host share or FUSE file system, a writable `proc` submount or mask, a writable inputs or native volume, a read-only stage, a duplicate, escaped or unreadable line, a missing `/proc` or volume, and a second network interface;
- VERIFY and the ELF sweep run on a fabricated stage tree with a fake `ldd`, including a stage source tree that still holds a record file.

### postgres-02 container hosts

`test/pq_containers/hosts_postgres02.py --profile dev|release` runs postgres-02 rows R1–R10 on three containers from `topology.py`: `host-a` (172.30.249.10, the primary), `host-b` (172.30.249.11, the recovering standby) and `app` (172.30.249.12). They share one Linux VM, its kernel, engine and disk, so they are not independent machines. It runs only after preflight is `READY` for the native volume and that profile's stage, so the stage must be built from the current revision.

`topology.py` creates the containers from the build image's exact ID with `--pull never`, on one internal bridge with the isolated gateway mode. Each has its own work volume at `/qa`. The native and stage volumes are mounted read-only. Host A exports a socket volume at `/fence-writer`, which `app` mounts read-only. The fixture scripts arrive by `docker cp` before a container starts; there is no bind mount. After start, each container must have one network at its address, no published port, no IPv4 or IPv6 default route, a kernel refusal for TEST-NET, exactly the expected volume mounts, no engine socket and the run's label. Cleanup removes only objects with the run's label. The older `private_bridge_fixture.py --assets --stage --local-libpq` mode streams those directories into labelled volumes instead.

The run reuses `private_bridge_fixture.py` and its modules, and adds hooks for the rows they do not cover. Host A's reviewed guard admits PQ TCP only from Host B, so `app` reaches Host A only through the co-located socket (spec Amendment 8, a user decision): as the dedicated logins `fw_route_writer`, `fw_primary_reader` and `fw_migration_owner`, each peer-mapped and with no TCP rule. It reaches Host B through the v5 reader. PostgreSQL TCP is therefore qualified only from `app` to Host B and between the hosts. The application migrations (`fw_route_marker` and the Kit tenant schema) run as `fw_migration_owner`, never as the bootstrap superuser `fw_admin`, which only provisions the fixture's own objects. `router_bridge_probe.ml` (built in the stage as `libexec/private-router-bridge-probe`) checks routing, single `Fresh` and `May_lag` reads, a lost COMMIT acknowledgement through `commit_gate.py`, endpoint loss and the Kit tenant writes. Every deployment probe output is checked against `docs/pq-postgres-private-standby-output-v1.schema.json`.

Each negative is checked against facts the run observed, never against printed text. The reused modules report a refusal through `test/pq_sql_server/fixture_evidence.py` (`witness(name, **facts)`) where they observe it: probe outputs, exit codes and counts of server log lines. The run reports its own refusals the same way. `EXPECTED_EVIDENCE` in `hosts_postgres02.py` holds the expected facts. A missing, repeated, unexpected or different witness fails the run, so a dropped fixture flag or a changed fixture path cannot leave a negative reported. The crossed-role controls are:

- the enrolled Host B reader's valid app-CA certificate presented for another role;
- on Host A, the WAL receiver's own certificate, and a SQL-CA certificate with the WAL login's DN, each presented for `fw_guard_reader`.

The SQL DN issued by the WAL CA is kept as a CA-separation case. Each Host A refusal is pinned by its reason, the SQLSTATE and message of its FATAL line: the two crossed roles pass TLS and fail PostgreSQL's certificate map (`28000 certificate authentication failed for user "fw_guard_reader"`), and the CA-separated certificate fails the installed guard (`28000 FWPQ login profile refused`). Revoking the primary reader's SELECT is checked with the standby reader activated first, so a pool to Host B exists: `Fresh` fails with 42501, and after the activation Host B logs no further TCP session and no statement by the standby reader. Revoking the standby reader's SELECT, once replayed, fails `May_lag` with 42501 and runs no statement on Host A.

`EXPECTED_RECEIPTS` gives each host's expected number of TCP receipts, admissions and refusals, and a mismatch fails the run. Host A expects 6 receipts, all from Host B: the WAL stream and the held SQL read are admitted, and the /24 relay attempt and three refused certificates are refused. Host B expects 23, all from `app`: 19 admitted (each single `Fresh` or `May_lag` read activates the standby reader first) and 4 refused (the crossed role, the /24 HBA, the CREATEDB drift and the fresh session after promotion).

The run holds everything written to file descriptors 1 and 2, its own output and any child's, until the sentinel check has read it. A failure's traceback is held too. The run reads the private keys and the admin password into memory as soon as the fixture has issued the keys, at three points of the run (start of streaming, after the WAL revocation, after promotion), and before cleanup whether or not the run failed, so an early failure is scanned against every key that existed. Only when none of them, no PEM private-key marker and no password-file line appears does it release the output. Otherwise it prints only the finding names. The last line is `PASS postgres02-container-hosts <profile> 10/10`, plus the engine residual. `test_topology.py` checks the topology, the IPC peer probe's engine path and the record checks offline with a simulated engine.

The spec's bounded TCP connect from the Mac to `172.30.249.10` is represented only by the route check that Amendment 4 put in its place. On the Mac, `route -n get 172.30.249.10` must find no route more specific than the default route, so no packet is sent. This shows the Mac's routing, not the VM's filtering. `topology.py` runs it as `host_route`.

### postgres-04 container hosts

`test/pq_containers/hosts_postgres04.py --profile dev|release` runs postgres-04 rows P0–P6 on the same three containers, plus the adversarial interposer from `interposer.py`. All four are Linux containers inside one VM, not independent machines. It reuses the postgres-02 fixture with `--separate-storage --qualify-sql --qualify-standby --qualify-fence`, and runs only after preflight is `READY` for that profile's stage.

The interposer is a fourth labelled container on the fixture bridge, at 172.30.249.13. For IP takeover it runs at Host B's address 172.30.249.11 after Host B's PostgreSQL is stopped and its container detached from the bridge; Host B is reattached afterwards. Its root file system is read-only and its only writable storage is a bounded tmpfs at `/work`. It mounts the native and stage volumes read-only and has no work volume. The disposable RSA and X25519-only material allowed by spec Amendment 9 exists only in that tmpfs and is destroyed with the container. Its agent serves one case at a time with `openssl s_server -msg`, whose transcript goes to its standard output and is held by the agent (no `-msgfile`), or a raw Python peer for plaintext PostgreSQL, an `N` reply and a stall. It reports only counts, the transcript's header lines (bounded) and whether a StartupMessage arrived, never key material or hex dumps.

- P0: the Task 2 TCP guards must be present at the stage revision, and `lib/db/postgres.ml` and `lib/postgresql_driver/` must be unchanged from the Task 6 base to it. The dev and release gates run the guards.
- P1: app → Host B (a `May_lag` read through the router), Host B → Host A WAL and Host B → Host A SQL guard read. Each session is checked in `pg_stat_ssl`, against the presented certificate's serial, by exactly one guard authorization line in each admitted session and its typed query, and its leaf and issuer are checked as ML-DSA-65. On the client side, a positive interposer control shows the helper's Certificate, CertificateVerify, Finished and StartupMessage reaching a peer that passes every check. P1 is reported as partly observed (spec Amendment 10): the helper has no client-side report channel and the guard no callback-hit counter, and `MLKEM768` and a fresh session are not observed on the three real sessions.
- P2: raw `openssl s_client` logins to Host A from the takeover address. The StartupMessage and a business query are pipelined, so a login would run the query. The client certificates are signed by Host B's SQL client CA from requests generated in the interposer, in memory. The alerts each client received are recorded with Host A's refusal reason. An RSA client leaf cannot be presented under Host A's mldsa65-only request: the client sends an empty Certificate, so that refusal is the missing-certificate one (Amendment 10).
- P3: the helper refuses each server presentation at 172.30.249.13, with zero client Certificate and CertificateVerify and no StartupMessage. The helper speaks direct TLS, so a raw `N` reply is not refused at once: like the stall, it ends at the helper's deadline, and both are checked for orphaned helper processes and directories.
- P4: crossed bundles and the impostor at Host B's address.
- P5 (spec Amendments 9 and 10): the `window` mode of `standby_reader_probe.ml` keeps a read admitted on generation 1 across the renewal while new admissions use the renewed certificate. The probe reports that the read is still in flight when generation 2's activation returns, and the harness sees Host B still running it on the generation-1 backend. A 30 s read admitted on generation 2 ends by the reader's 2 s statement timeout, within 5 s of generation 3's activation, and the retired generation's backend then closes. The 5 s bound is not exercised: the reader's client deadline (`statement_timeout_ms / 1000 + 0.25` s, about 2.25 s) ends every admitted read first, so P5 is reported as partial. Revocation, the restarted reader, Host B's CRL and the lost COMMIT acknowledgment on Host A's co-located socket are also checked.
- P6: a wrong helper digest, packer RSA input and a non-canonical address.

Every negative and control is checked against `EXPECTED_EVIDENCE`, and every Host A and Host B TCP session must be admitted or refused in its own log lines. The output is held for the sentinel check, which also covers the interposer's keys. Before the last line, one `partial` line per partial row gives its reason. The last line is `PARTIAL postgres04-container-hosts <profile> 5/7 full partial=P1,P5`, plus the engine residual: P1 and P5 run and meet their observed facts but are never counted as full passes (spec Amendment 10). With `FRAMEWORK_CONTAINER_HOSTS=required` a `PARTIAL` line exits 1, so an exit-code-only wrapper never reads it as a pass (spec Amendment 11). P2 asserts the alert each TLS refusal's client received: `certificate_expired`, `unknown_ca` and `unsupported_certificate` for the expired leaf, the untrusted issuer and the wrong EKU, and `handshake_failure` for the RSA client CA, the extra RSA certificate and the mixed ML-DSA-44 issuer, which are not distinguishable by cause. The P5 check that Host B still runs the short read after the takeover is one query on a `psql` session opened before the takeover, not a new `docker exec`. A peer that does not stop is killed locally and its agent is also halted inside the interposer. `test_hosts04.py` checks offline that the matrix matches the spec's P2 and P3 lists, and checks the server configurations, the transcript and login parsers, and the interposer's container arguments and isolation check.

### Container-hosts alias

`dune build @test/pq_containers/container_hosts --force` runs `qualify.py`: preflight, the isolation check, `hosts_postgres04.py` and `hosts_postgres02.py`, in that order, for the dune profile's stage, and writes `container-hosts-result.json` in the build directory ([how to run](postgresql.md#container-hosts-qualification-opt-in)). It uses `(deps (universe))` and is not attached to `runtest`. Each step runs from the checkout dune was started in (`DUNE_SOURCEROOT`, which must be the git top level holding the same `qualify.py`), and its last line, exit status and row file must agree, or the run fails. Each step has a generous wall-clock bound; past it the step is interrupted, then killed, and the run fails. `test_qualify.py` checks offline, under `runtest` and against a throwaway git checkout of the steps' files (so it also passes on a `git archive` copy or a release tarball), the step order, every skip and failure in both modes against the fake engine, including a context name that does not exist, the PASS and PARTIAL lines and the result schema. The full gate's "no container engine reachable" condition is shown the same way, with `FRAMEWORK_CONTAINER_CONTEXT` naming a context that does not exist; colima itself is not stopped (spec Amendment 11).

## Development server boundaries

`framework-demo serve --help` lists the loopback listener settings. Development and test profiles bind numeric IPv4 loopback only. Send exactly one Host field containing `127.0.0.1:<bound-port>`. Port 80 also accepts `127.0.0.1`. Forwarded headers supply no authority. The defaults are a 15-second cooperative request deadline, a 64 KiB body, 16 KiB of headers and 128 active connections. Chunked request bodies require strict framing and reject trailers and extensions.

The default serves one HTTP/1.1 request per connection. Use `framework-demo serve --keep-alive` to allow up to 16 requests in sequence with a two-second idle limit after each reusable response. The first request's deadline starts at accept. Each later request gets its own deadline when input becomes available. The listener consumes the full framed request and completes the response before dispatching any pipelined successor. It checks Host and authorization anew and creates a fresh trace, logger and provider scope for each request. The final response at the request limit carries `Connection: close`. The writer also emits that header when the request asks to close or a terminal error permits a final response. Closing the listener's owning switch cancels idle and active connections. [Loopback reuse checks](../test/http_keep_alive/test_wire.py) · [Owned account checks](../test/http_keep_alive/test_accounts.py)

The transport owns checked request-head parsing, bounded body reading, and response framing directly on Eio. It uses Cohttp's public header/method/status data interfaces, but does not invoke its request parser, body reader, or private writer. The review found unchecked trimming in the candidate request parser, permissive chunk handling, and response-framing behavior that did not meet this framework's boundary requirements. Empty header values, controls, chunk framing, HEAD, and 204/205/304 responses now have explicit tests. Chunk-size lines are limited to 16 hexadecimal digits before further input is consumed; decoded body and connection limits still apply. Cohttp Eio remains installed only for negative policy fixtures, not as a runtime dependency of `framework-http`.

Any dependency update must run wire-level regressions before changing the pin. The request deadline includes reading, dispatch and writing. The writer allows up to 200 ms for a fixed error while that request has no committed output. A handler receives the selected endpoint’s typed guard and validated input. The ordinary `Http` facade has no request reader, dispatch, listener or response projection. Bind public routes using `Http.public_get` and `Http.route endpoint (fun () () -> ...)`. The reviewed root assembles mandatory routes before either serving or emitting the offline `routes --json` manifest. Eio cancellation covers operations that yield. CPU isolation, response budgets, graceful draining, production logging, and reverse-proxy qualification remain work items.

For numbered public GET navigation, declare `Http.public_paged_get ~name ~path ~reason ~default_per_page`. The handler accepts `(unit, Http.page_input)` as its guard and input. Missing fields default to page 1 and the declared size. The optional query accepts `page` from 1 to 10,000 and `per_page` from 1 to 100 in either order. Values use canonical unsigned decimal spelling. Duplicate or unknown keys, percent encoding, malformed fields and an empty query after `?` return HTTP 422 before the handler runs. The canonical base path on its own serves the first page. See the [numbered page links](postgresql.md#numbered-page-links) for rendering and repository integration.

## Dependency checks

`opam install . --deps-only --with-test --yes` includes the pinned `opam-audit` development tool. The full workflow checks the actual switch export and a separate advisory input that matches the repaired binding to its upstream base version. Both checks fail on findings or scanner errors. Rebuild the binding when changing the libpq prefix and inspect the executable linkage. [Dependency audit](dependency-audit.md).

## Contribution rules

Keep application code behind the typed facades. Add a failing behavioral or compile-failure regression before changing security boundaries. Compiler warnings 8 and 74 are errors in both build profiles. Do not add raw HTML, SQL, filesystem, networking, shell, serialization, unsafe primitives, or native bindings as convenience shortcuts; propose the capability interface and reviewed exception first.

There is no release workflow, production certification, or project license decision yet. Do not publish packages until the release and licensing gates are resolved.
