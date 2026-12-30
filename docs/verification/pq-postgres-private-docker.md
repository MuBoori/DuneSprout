# Local container infrastructure for PostgreSQL PQ qualification

The older recorded native and stage volumes used unpatched OpenSSL. The
[current recipe](../dependency-audit.md) requires six additional patch files.
Rebuild and record the native volume, then both stages, before live qualification.
Historical results below describe the older recipe.

This infrastructure check uses two disposable Linux arm64 containers on an
internal bridge inside one local Linux VM. Both containers share that VM's
kernel and engine; they are not independent machines. The check leaves
engine lifecycle to the operator. It names the image only by its exact local
ID, disables pulls, publishes no port and removes only the containers and
bridge that carry its own random label.

`test/pq_containers/engine.py` selects the engine. The context comes from
`--context`, then `FRAMEWORK_CONTAINER_CONTEXT`, then `colima`. Its endpoint
must be a Unix socket at `$HOME/.colima/<profile>/docker.sock` or
`$HOME/.docker/run/docker.sock` (Docker Desktop's `desktop-linux`). The
check resolves the socket's real path, following any linked directory such as
`~/.colima`. The socket itself must not be a link. It must be owned by the
current user and must not be group- or world-writable. Every real parent up
to `/` must be a directory owned by the user or root. It must not be group-
or world-writable, except a root-owned sticky directory such as
`/private/tmp`. Mode bits do not describe access control lists, so the socket
and every real parent with enforced ownership must have no ACL entry that may
grant access. A path whose ownership is not enforced fails the ownership check
below instead. On macOS
the extended ACL is read with `acl_get_link_np`; deny-only entries, such as
the `everyone deny delete` on home directories, are accepted, and an `allow`
entry, an entry whose type is not exactly `deny` (such as `denyx` or
`allow,deny`), an unexpected header line, or an ACL that cannot be read
(`acl_get_link_np` failing with anything but `ENOENT`, or `acl_to_text`
failing) is refused. On Linux any POSIX access ACL is refused, and so is a
read error other than `ENODATA` or `ENOTSUP`. `DOCKER_*` variables are removed from the CLI's environment.
Every call names the real socket path with `--host`. A `tcp://`, `ssh://`,
`npipe://` or other endpoint is a failure.

Owner and mode checks prove nothing on a mount that ignores ownership. The
check reads each path's mount with `statfs` (`MNT_IGNORE_OWNERSHIP`) and
the `mount` table (`noowners`). Either signal marks the path as
ownership-disabled. Such a socket fails with
`FAILED container-hosts: socket_ownership_unenforced`, in every mode. On a
single-user host, `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1` allows it. An empty
value is the same as unset. Any other value fails with
`invalid_trust_noowners`. Two cases fail with the same code even with the
trust setting: a path whose mount neither method can classify, and a path on
a filesystem whose owner and mode are synthesized or forwarded (`vfat`,
`msdos`, `exfat`, `ntfs`, `ntfs3`, any FUSE type, `9p`, `virtiofs`). On
macOS the `statfs` type name (`f_fstypename`) also counts: a network or FUSE
type (`nfs`, `smbfs`, `afpfs`, `webdav`, `cifs`, `autofs`, `macfuse`,
`osxfuse`, any `fuse*` name) or an empty name makes the path unclassified,
because the `mount` table check skips network mounts and their owner and mode
come from another system. A deny list misses new types such as FSKit's `lifs`,
`fskit` or `ftp`, so on macOS only a `statfs` type of `apfs` or `hfs` with
`MNT_LOCAL` set is classified; any other type, or a mount without
`MNT_LOCAL`, is unclassified. Linux
has no `statfs` ownership flag and no `noowners` option, so on Linux that
filesystem list and the mount table are the only ownership signals. A run with that setting
carries the residual `noowners-socket`, meaning another local user could
replace the socket. The preflight line reads `READY residual=noowners-socket`.
The isolation check prints a `Residual noowners-socket` line and ends its PASS
line with `residual=noowners-socket`. Its owner and mode checks on that mount
are not evidence.

`test/pq_containers/preflight.py` first reports `READY`,
`SKIPPED container-hosts: <reason>` or `FAILED container-hosts: <reason>`.
A skip exits 0, or 1 with `FRAMEWORK_CONTAINER_HOSTS=required`. A failure
exits 1 in both modes. An error inside the isolation check itself ends with
`FAILED container-hosts: isolation_check_failed` and exits 1.

Run from the reviewed checkout while the local engine is available:

```sh
python3 -B test/pq_postgres/check_private_docker_socket.py \
  --image sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a \
  --expect-major 16
```

The bridge reserves `172.30.249.0/24` and uses isolated IPv4 gateway mode.
A subnet conflict prevents fixture startup. The synthetic client at
`172.30.249.11` opens a real PostgreSQL connection to `172.30.249.10` and
selects the server and client addresses with a fixed marker. Docker inspection
checks exact single-network membership, no bound ports and only tmpfs mounts.
Independent kernel route checks and a reserved TEST-NET socket attempt from
each container check egress refusal. On the Mac, `route -n get 172.30.249.10`
must find no route more specific than the default route. This lookup sends
no packet. It shows only that the Mac has no route into the VM's container
subnet, so traffic to that address would leave through the default gateway.
It does not test the VM's own filtering. A cloned host route (macOS
`WASCLONED`, left by earlier traffic to that address through the default
gateway) also names `172.30.249.10` as its destination, so the check fails
until that route expires or is deleted. This false failure is accepted: the
check does not try to tell a cloned default route from a real one. The engine's containers, networks and volumes
are listed before and after the run and must be identical after cleanup. The
check uses temporary trust authentication inside the owned bridge. This is
socket and isolation evidence. The PQ handshake, PostgreSQL 19 guard and
physical receiver are separate checks.

On this host `~/.colima` links to `/Volumes/Example/colima`. That volume has
ownership disabled (`diskutil info`: Owners Disabled; mounted `noowners`).
Without the trust setting, the run on 2026-12-08 refused in both modes:

```text
FAILED container-hosts: socket_ownership_unenforced
```

The same run with `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1` used colima
(context `colima`, Docker 29.5.2 server, linux/arm64, `vz` VM) and the cached
`postgres:16` image
`sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a`.
This record carries the `noowners-socket` residual. Nothing here shows that
another local user could not have replaced the socket.

```text
Engine context colima at unix:///Volumes/Example/colima/default/docker.sock, image sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a
Residual noowners-socket: the engine socket is on a mount that ignores file ownership, so its owner and mode prove nothing; another local user could replace it (allowed by FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1 on a single-user host)
PostgreSQL 16.16 (Debian 16.16-1.pgdg13+1) SQL over internal bridge 172.30.249.11 -> 172.30.249.10
Bridge is internal, IPv4-only, with isolated gateway mode
Both containers joined only the owned bridge, with no published ports or default routes
Linux rejected synthetic outside connections from both endpoints before transmission
Host route lookup for 172.30.249.10: no specific route, only the default route via en1 (no packet sent)
Cleanup removed 2 containers and 1 network by label; other containers, networks and volumes unchanged (1, 4, 3)
PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket
```

With a throwaway `HOME`, preflight was also run against the real Docker CLI
with these contexts:

- A missing context printed `SKIPPED container-hosts: context_absent`.
- A context naming a missing socket printed `engine_unreachable`. So did a
  socket that was bound but had no listener.
- Each skip exited 0, and exited 1 with `FRAMEWORK_CONTAINER_HOSTS=required`.
- A `tcp://` context and a `unix:///var/run/docker.sock` context printed
  `FAILED container-hosts: context_not_local_unix`. Both exited 1 in both modes.

`test/pq_containers/test_engine.py` runs offline under `runtest`, with a fake
`docker` on `PATH`. It covers:

- every skip code and these refusals;
- `DOCKER_HOST` and `DOCKER_CONTEXT`;
- the real-path chain, with an injected owner and mode for the socket and
  for one directory (another owner, sticky and non-sticky world-writable,
  group-writable, not a directory), and a different file at the real path;
- ACLs, with an injected reader, the readers' error branches with a faked C
  library and platform (`EACCES` and `acl_to_text` failures refuse, `ENOENT`
  and Linux `ENODATA` mean no ACL), and live on macOS with `chmod +a`;
- both ownership detection methods, using fake `statfs` and `mount` data,
  unreliable filesystem types, network and FUSE `statfs` type names, types
  outside `apfs` and `hfs` and mounts without `MNT_LOCAL`, and on
  macOS the live `statfs` flags of `/` (`MNT_LOCAL`, `MNT_ROOTFS`), its type
  name `apfs`, and agreement with the mount table;
- the trust setting, refusal of unclassified mounts even with it, and the
  residual line;
- the route lookup parser;
- digest mismatches;
- label-scoped cleanup, including objects that vanish mid-cleanup (with the
  daemon's exact not-found wording for that object) and removal errors that
  must stop cleanup;
- the isolation check against the fake engine: a PASS with and without the
  residual, a failure for a specific host route, a cleanup error, and a
  rejected bridge, each ending with its closed line.

An earlier run of the previous script on Docker Desktop (`desktop-linux`)
used the cached `postgres:18` image and reported PostgreSQL 18.7.

## Offline native prerequisites

The build uses the source archive hashes reviewed for the existing PostgreSQL 19
fixture and its OpenSSL 3.5.10 profile. [Existing source qualifications](pq-postgres-native-2026-12-05.md)
The user authorized the downloads (spec Amendment 1, Open question 2). The
earlier Debian Trixie build image `sha256:12c8070375a61a50d98d7c736cec95d572f0518693495423ea8629429255e8db`
is not on this engine, and plain `debian:trixie` lacks GCC, Make and Python.
The build image is therefore the official `buildpack-deps:trixie` arm64 image,
local ID `sha256:53cc146418fe93a530d1e2dc2deac5ed5b075e3612d5e17ab3b5f6bfaade48fb`.
It supplies GCC, Make, Perl, Python 3 (with `tarfile` `filter=`), pkg-config, m4
and `libgmp-dev`. Bison and flex come from the three pinned Debian arm64
packages, which the build script installs with `dpkg -i`.

### Inputs volume

Fetching is a separate, user-authorized step outside the fixtures. The six
authorized files were fetched into a private directory outside the checkout
(`~/fw-pq-inputs/`). `test/pq_containers/inputs.py` pins them:

| Volume path | SHA-256 |
|---|---|
| `postgresql-19.0.tar.bz2` | `a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d` |
| `openssl-3.5.10.tar.gz` | `809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03` |
| `debian/bison_2%3a3.8.2+dfsg-1+b2_arm64.deb` | `36b26ef0700504923089b4920e0bd704ff03de750515c90399cbc69bf43aed6d` |
| `debian/flex_2.6.4-8.2+b4_arm64.deb` | `2b5f5aa509bc12ef82cc42b854704ff538efabea9824b49ed53418f1eba43d51` |
| `debian/m4_1.4.19-8_arm64.deb` | `6f1cd89c9f42844682e2aa8529511f53ad44d4ecb0f1df459a7302be0e1d4f85` |
| `postgresql-15.20.tar.bz2` | `30e65cbbb771a39b553ed2df7e65622e65647aed55dbc19bd0fe853ff0a08442` |

The first five lines are the build script's own hash list, byte for byte; an
offline test checks this, and checks the OpenSSL and PostgreSQL 15.20 pins
against `config/native-dependencies.json`. PostgreSQL 15.20 is not used by this
build. It is carried for the Linux non-SSL libpq of the OCaml stage.

```sh
python3 -B -I test/pq_containers/inputs.py verify ~/fw-pq-inputs
FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1 \
  python3 -B -I test/pq_containers/inputs.py populate ~/fw-pq-inputs
```

`verify` reads only the directory. It accepts a Debian file saved without its
URL-encoded epoch (`bison_3.8.2+dfsg-1+b2_arm64.deb`). It refuses a missing
file, a link, two candidate files for one pin, and any other hash, before the
engine is contacted. `populate` verifies again, refuses an existing volume,
then creates `fw-pq-inputs-<digest>`, where the digest is the first 16 hex
digits of the SHA-256 of the manifest `inputs.sha256` (the `sha256sum` list
above). The files reach the volume as a tar stream through `docker cp` into a
created, never-started, offline container: root-owned, mode 0444, no bind
mount. An offline, read-only container then runs `sha256sum -c inputs.sha256`
inside the engine. A failure removes the volume.

### Build

`test/pq_containers/build_native.py build` runs the unchanged
`test/pq_postgres/build_private_linux_native.sh`. It is invoked explicitly and
never from an alias. It first checks the build image ID and the inputs
volume's manifest digest against `test/pq_containers/artifacts.json`. The
output volume is `fw-pq-native-<digest>`, where the digest is the first 16 hex
digits of a recipe hash over the image ID, the inputs manifest digest, the
build script's SHA-256, the build container's resource and security
arguments and the seal's tree format. An existing output volume is refused, so a volume is never reused
or overwritten. The build container is created with `--pull=never`,
`--network none`, `--memory 3g` (no swap), `--cpus 2`, `--pids-limit 256`,
`--security-opt no-new-privileges`, `--restart no`, a 1,200 MiB executable
`/build` tmpfs, `--cap-drop ALL` with no capability added back, and
`TAR_OPTIONS=--no-same-owner`. The script runs as root for `dpkg -i`, `tar`
and `make install` on root-owned paths. Since Task 4 fix round 1 it builds
without `CHOWN`, `DAC_OVERRIDE`, `FOWNER` or `FSETID`: `tar` keeps the
extracting user as owner, and nothing else needs those capabilities. Every
helper container (checks, seal, copies, preflight) drops every capability. The inputs volume is mounted read-only at
`/inputs`, the output volume at `/opt/framework-pq`, and the script arrives by
`docker cp`. There is no bind mount and nothing from `/Volumes`.

A failed build shows, from a read-only container, that the output volume
holds no `build-complete` marker, and then removes it. After a successful
build a read-only, offline container checks:

- `build-complete` exists and `sha256sum -c native-artifacts.sha256` passes;
- the recorded `postgres-linkage.txt` and a fresh `ldd` both resolve
  `libssl.so.3` and `libcrypto.so.3` under `/opt/framework-pq/openssl-server/lib`;
- the client prefix's `configuration.h` defines `OPENSSL_NO_DEPRECATED` and
  `OPENSSL_NO_ENGINE`;
- the server prefix defines `OPENSSL_NO_ENGINE` but keeps the deprecated API,
  which stock PostgreSQL needs for temporary DH;
- OpenSSL records `no-legacy` with no `configuration.h` macro (its Configure
  skips `legacy` when it writes feature macros). So for both prefixes the
  check requires empty `engines-3` and `ossl-modules` directories (`install_sw`
  creates both even when nothing is built), a working `openssl list -providers`,
  and a failing `openssl list -providers -provider legacy`. On the build
  image's own OpenSSL the same probe fails with an empty modules directory
  and succeeds with Debian's legacy module, so it does detect the module.

These checks run as a script that `test_native_inputs.py` also runs offline
with `/bin/sh`, against a fabricated `/opt/framework-pq` tree with a fake `ldd`
on `PATH` and fake `openssl` programs: each check has a case that breaks only
that fact and must fail with its own message (missing marker, a tampered
artifact, linkage text, `ldd` resolution of each library, each
`configuration.h` macro, engines, provider modules, the default provider and
the legacy provider in each prefix).

**The build does not remove RSA or classical algorithms.** Both prefixes keep
OpenSSL's RSA, ECDSA, Ed25519, X25519 and finite-field DH implementations;
`no-deprecated`, `no-engine` and `no-legacy` remove only deprecated APIs,
engines and the legacy provider. The PostgreSQL 19 server built here therefore
accepts RSA certificates and classical key exchange unless it is configured
otherwise. PQ-only and no-RSA enforcement comes from the later profile checks
(the P rows of the container-host design: the PostgreSQL 19 guard, the helper's
post-handshake checks and the negative peers), not from this build.

Only after these checks pass does a second offline container, with every
capability dropped and the output volume writable, **seal** the volume: it
writes `framework-tree.sha256`, a sorted listing of every directory, every
regular file with its SHA-256 and every symlink with its target, each with its
permission bits, owner and group. As its last write it adds
`framework-verified`, naming that listing's SHA-256. The two seal temporaries
(`framework-tree.sha256.tmp`, `framework-verified.tmp`) are left out of the
listing because the seal writes them in place. The seal and every use refuse
a volume that still holds either one. A sealed
volume is never sealed again. A build container left running by a killed
driver can still finish and write `build-complete`, but it can never write the
marker, so its volume is unusable.

Every use checks the seal, not only a manifest digest: preflight's artifact
check (`engine.artifact(..., sealed=True)`) runs in an offline, read-only,
capability-free container and fails unless the marker exists, names the
listing, and a fresh listing of the whole tree equals it; it then compares the
listing's SHA-256 with the pin. The inputs volume is checked with
`sha256sum -c inputs.sha256` at every use, not only by its manifest digest.
`--record` writes the volume, recipe, container arguments, the build script
digest, the sealed listing's SHA-256, and `native-artifacts.sha256` with its
SHA-256 and entries into `artifacts.json`.

### Negative cases

`build_native.py negatives ~/fw-pq-inputs` runs the unchanged build script
against throwaway volumes that carry the run's random label:

- a copy of the inputs with one bit flipped in `postgresql-19.0.tar.bz2`;
- the inputs without `debian/m4_1.4.19-8_arm64.deb`;
- the correct inputs with an output volume that already holds a file;
- `build_native.py`'s own refusal of an existing output volume.

Run on 2026-12-08 on colima with `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, so this
record carries the `noowners-socket` residual:

```text
PASS negative tampered-archive: exit 1, build-complete absent, saw 'postgresql-19.0.tar.bz2: FAILED': True
  postgresql-19.0.tar.bz2: FAILED
  sha256sum: WARNING: 1 computed checksum did NOT match
PASS negative missing-deb: exit 1, build-complete absent, saw 'debian/m4_1.4.19-8_arm64.deb: FAILED open or read': True
  debian/m4_1.4.19-8_arm64.deb: FAILED open or read
  sha256sum: debian/m4_1.4.19-8_arm64.deb: No such file or directory
  sha256sum: WARNING: 1 listed file could not be read
PASS negative non-empty-output: exit 1, build-complete absent, never reached 'postgresql-19.0.tar.bz2: OK': True
PASS negative existing-output-volume: refused before any container
cleanup removed 0 containers, 0 networks and 6 volumes by label
PASS negatives 4/4 residual=noowners-socket
```

Each failed run exited before compiling anything. The non-empty output was
refused by the script's emptiness check, before any hash was read.

### Results

The build ran on 2026-12-08 on colima (context `colima`, Docker 29.5.2,
linux/arm64, `vz` VM) with `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, so this
record carries the `noowners-socket` residual. The image was
`buildpack-deps:trixie` `sha256:53cc146418fe93a530d1e2dc2deac5ed5b075e3612d5e17ab3b5f6bfaade48fb`
(GCC 14.2.0, with bison 3.8.2, flex 2.6.4 and m4 1.4.19 from the pinned
packages). The `/build` tmpfs held 233 MiB at the end. Nothing was fetched
and no network was attached. The read-only check printed:

```text
check build-complete present
/opt/framework-pq/postgres/bin/postgres: OK
/opt/framework-pq/postgres/bin/psql: OK
/opt/framework-pq/openssl-server/lib/libssl.so.3: OK
/opt/framework-pq/openssl-server/lib/libcrypto.so.3: OK
/opt/framework-pq/openssl-client/lib/libssl.so.3: OK
/opt/framework-pq/openssl-client/lib/libcrypto.so.3: OK
	libssl.so.3 => /opt/framework-pq/openssl-server/lib/libssl.so.3 (0x0000eb8a8cee0000)
	libcrypto.so.3 => /opt/framework-pq/openssl-server/lib/libcrypto.so.3 (0x0000eb8a8c940000)
check ldd resolves libssl and libcrypto under openssl-server/lib
check openssl-client defines OPENSSL_NO_DEPRECATED and OPENSSL_NO_ENGINE
check openssl-server defines OPENSSL_NO_ENGINE and keeps the deprecated API
check both prefixes install no engines or provider modules and cannot load the legacy provider
OpenSSL 3.5.10 1 Dec 2026 (Library: OpenSSL 3.5.10 1 Dec 2026)
postgres (PostgreSQL) 19.0
 '--prefix=/opt/framework-pq/postgres' '--with-ssl=openssl' '--without-icu' '--without-readline' '--without-zlib' 'LDFLAGS=-L/opt/framework-pq/openssl-server/lib -Wl,-rpath,/opt/framework-pq/openssl-server/lib' 'CPPFLAGS=-I/opt/framework-pq/openssl-server/include' 'PKG_CONFIG_PATH=/opt/framework-pq/openssl-server/lib/pkgconfig'
fe04e1ff300f94fe526d96dc1c793d435de0cb5de9118aa46817b58730399ca1  native-artifacts.sha256
```

| Record | Value |
|---|---|
| Inputs volume | `fw-pq-inputs-19570ec857ea5a03` |
| `inputs.sha256` SHA-256 | `19570ec857ea5a03577526771cec53d6720ae61ea3f8580a3b459977411aa07b` |
| Native volume | `fw-pq-native-58e23a4ab0ca97d4` |
| Recipe | `58e23a4ab0ca97d48721e9eedf7d8cfd5ab8e84b5b842242164888c3cd6074ef` |
| Build script SHA-256 | `b6727388823566fc5ab2940473a8363b0b9e79e92aac07fddad03222e16d7c40` |
| `native-artifacts.sha256` SHA-256 | `fe04e1ff300f94fe526d96dc1c793d435de0cb5de9118aa46817b58730399ca1` |
| `postgres` | `539c2d3b0d2c353b9ccea68c01a0a898333910ebab7cdc717df04a8a9d94fcbc` |
| `psql` | `85b899792ff4d4daf07e0700d21896f0ee3b60dc526f7bf62f7928eaa5464892` |
| `openssl-server` `libssl.so.3` | `756735f106b2fbde2450715e9f2ec332bb41b4ed436169a15c8758d8b53634be` |
| `openssl-server` `libcrypto.so.3` | `3e63bd3d5eede4c7370582533a2a6d370e0609324c2c7dccb8ffdabdbd7ffefe` |
| `openssl-client` `libssl.so.3` | `ca0ffdcee77c8f11669e57dfd44ad67e7516e47fddf98762662e82254b08c969` |
| `openssl-client` `libcrypto.so.3` | `d37a2bbbf9c7a613832a554509db84a23dd7330838edc9128e06cc3a6b5388d0` |

These values are recorded in `test/pq_containers/artifacts.json`. Preflight
then hashed both manifests in an offline, read-only container and printed
`READY residual=noowners-socket` with
`--image sha256:53cc1464… --artifacts` naming both volumes. The engine
inventory after the run differs from the one before only by these two
labelled volumes; `crawler-db-1` and its network and volume are unchanged.

The first build attempt that day compiled and linked the same way
(`sha256sum -c` and both linkage checks passed). Its check then wrongly
required an `OPENSSL_NO_LEGACY` macro, which OpenSSL never writes, so it
failed and removed the output volume as designed. The check above replaced
it, and the build was rerun from a fresh volume. The artifact hashes of the
first attempt were not kept, so this record makes no reproducibility claim. It
shows only that the pinned inputs build offline on this engine. The PQ profile,
the PostgreSQL 19 guard and the container hosts are separate checks.

### Hardened rebuild (Task 3 review)

The Task 3 review asked for dropped capabilities, a whole-tree manifest and a
marker that only the checked path writes. The recipe now includes the
container arguments, so the rebuild on 2026-12-08 (same engine, image and
inputs, `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, so the `noowners-socket`
residual applies) wrote a new volume. It built with only `CHOWN`,
`DAC_OVERRIDE`, `FOWNER` and `FSETID`, and every check above passed:

```text
check all native checks passed
check sealed framework-tree.sha256 7e3e7d317bcc70aad847e33ce7717c23f150e29e97feb14ea62441bafd9931a0 and framework-verified
PASS native-build fw-pq-native-55d3d7334a6f817e sha256=7e3e7d317bcc70aad847e33ce7717c23f150e29e97feb14ea62441bafd9931a0 residual=noowners-socket
```

| Record | Value |
|---|---|
| Native volume | `fw-pq-native-55d3d7334a6f817e` |
| Recipe | `55d3d7334a6f817e64502fa79928a0ceb59af7841f90e287b78ad8b03be7dda3` |
| `framework-tree.sha256` SHA-256 (the pin) | `7e3e7d317bcc70aad847e33ce7717c23f150e29e97feb14ea62441bafd9931a0` |
| `native-artifacts.sha256` SHA-256 | `e2fb307079079cf9d12afd75dedc6a21565de0961d4a61d045d8d75c09f3332b` |
| `postgres/bin/postgres` | `539c2d3b0d2c353b9ccea68c01a0a898333910ebab7cdc717df04a8a9d94fcbc` |
| `postgres/bin/psql` | `85b899792ff4d4daf07e0700d21896f0ee3b60dc526f7bf62f7928eaa5464892` |
| `openssl-server/lib/libssl.so.3` | `756735f106b2fbde2450715e9f2ec332bb41b4ed436169a15c8758d8b53634be` |
| `openssl-server/lib/libcrypto.so.3` | `0fa5889a3bcec67efbdfaa16c679110d12ce711395fc9c5f025d220bd2105cb8` |
| `openssl-client/lib/libssl.so.3` | `ca0ffdcee77c8f11669e57dfd44ad67e7516e47fddf98762662e82254b08c969` |
| `openssl-client/lib/libcrypto.so.3` | `d08318eba483af994dcb6b44eccfbd5c1dac531a8b8b38b7a0096309ae9d28f1` |

`postgres`, `psql` and both `libssl.so.3` files are byte-identical to the first
build; both `libcrypto.so.3` files differ. This record makes no
reproducibility claim. Preflight then ran the use-site checks (`sha256sum -c`
of the inputs, the seal and whole tree of the native volume) and printed
`READY residual=noowners-socket`. The same check on the earlier, unsealed
`fw-pq-native-58e23a4ab0ca97d4` (which holds `build-complete` but no marker, the
state an orphaned build would leave) printed `refused: no framework-verified
marker` and `FAILED container-hosts: artifact_digest_mismatch:native-old`.
That earlier volume is superseded and no longer pinned; it was left in place.

### No-capability rebuild (Task 4 fix round 1)

The seal format changed (fix round 1, M7): the tree listing now records each
entry's mode, owner and group, and the seal temporaries must be absent. The
recipe names that format, and the build container now adds no capability back
(M9). So on 2026-12-09 the native volume was rebuilt on the same engine, image
and inputs (`FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, residual `noowners-socket`).
The build took about 5.5 minutes, and every check above passed:

| Record | Value |
|---|---|
| Native volume | `fw-pq-native-a044d6ef56d65281` |
| Recipe | `a044d6ef56d652810b21883e465575e04c438627f6270f6e431b58b1f86fd3c6` |
| `framework-tree.sha256` SHA-256 (the pin) | `a2c5902e9507ba4c3760b2b3ab2745a608251c697ee906bd3f068c3adda39cd8` |
| `native-artifacts.sha256` SHA-256 | `d46a8e71688d28b2036b9ab1d9a0387db7d9f30ed1896e780754cb3337958f49` |

`postgres`, `psql` and both `libssl.so.3` files are byte-identical to the
earlier builds. Both `libcrypto.so.3` files differ again
(`openssl-server` `423d13a7…`, `openssl-client` `c14abc74…`); as before, this
record makes no reproducibility claim. The superseded, unsealed
`fw-pq-native-58e23a4ab0ca97d4` was removed by exact name after its labels
were confirmed. `fw-pq-native-55d3d7334a6f817e`, sealed in the old format and
no longer pinned, was left in place.

### Retention and removal

The inputs volume, `fw-pq-native-a044d6ef56d65281` and the two stage volumes
`fw-pq-stage-8c4e7b450e1e-dev` and `fw-pq-stage-8c4e7b450e1e-release` are kept, so
later tasks can mount them read-only. The superseded
`fw-pq-native-55d3d7334a6f817e` is unpinned and may be removed by the operator.
They carry the label `framework.fixture.pq-containers.artifact` (`inputs`,
`native` or `stage`) and `framework.fixture.pq-containers.manifest` (the manifest or
recipe digest). Nothing else on the engine is touched, and nothing is pruned.
To list and remove them:

```sh
docker volume ls --filter label=framework.fixture.pq-containers.artifact
docker volume rm fw-pq-inputs-19570ec857ea5a03 fw-pq-native-a044d6ef56d65281
docker volume rm fw-pq-stage-8c4e7b450e1e-dev fw-pq-stage-8c4e7b450e1e-release
docker volume rm fw-pq-native-55d3d7334a6f817e   # superseded, unpinned
```

Run `docker` here through the same pinned socket as `engine.py`
(`--host unix://<real socket path>`). Rebuilding after a change to the image,
inputs, build script or build container arguments gives a new volume name. Rebuilding the same recipe
requires removing its volume first.

### Opam archives for the Linux stage (Task 4)

`python3 -B -I test/pq_containers/inputs.py missing-opam` is offline. It reads
`dependencies.opam.export` and `.opam-root/download-cache`, and counts an
archive as cached only when a cache file named by one of its recorded
checksums also has that checksum. On 2026-12-08 it found:

```text
ocaml-system.5.5.2	extra-source gen_ocaml_config.ml.in	https://raw.githubusercontent.com/ocaml/ocaml/bcb802e851a1391ac6fff957d63b0edbf849225a/tools/opam/gen_ocaml-system_config.ml.in	sha256=71bcd3d35e28cbf71eda81991c8741268f4b87ced71573b2e75f64f136cebfc1 md5=093e7bec1ec95f9e4c6a313d73c5d840
missing 1 of 111 source archives (110 cached in 88 files whose content matches; 116 installed packages, 7 without a source)
```

This listing joins the authorization request for Task 4, which fetches. Task 3
fetched nothing. The export comes from the macOS `ocaml-system` switch, so the
one missing file is the `ocaml-system` configuration template. The Linux stage
uses `ocaml-base-compiler.5.5.2` instead, whose compiler source (spec item 6)
and the opam binary are not in this listing.

On 2026-12-08 (Task 4) these authorized files were fetched on the Mac into new,
empty directories under `~/fw-pq-inputs/fetch-2026-12-08/` and checked as
untrusted data before any use:

| File | Source | SHA-256 | Checked against |
|---|---|---|---|
| `opam-2.6.1-arm64-linux` | `https://github.com/ocaml/opam/releases/download/2.6.1/opam-2.6.1-arm64-linux` | `8b24ef2f3f44a31763f54878454fb52afa1f2db7e00abed58b8d4e7ee7e290a6` | GitHub's release asset digest (same SHA-256) and the SHA-512 `078003be…a7a04b05` that opam's official `shell/install.sh` (master, `VERSION='2.6.1'`) lists for this binary |
| `ocaml-5.5.2.tar.gz` | `https://github.com/ocaml/ocaml/releases/download/5.5.2/ocaml-5.5.2.tar.gz` | `bb3ffef5e4fce4f04915b9f254f570663311e1f227fd669aa87a5ef7de9a1523` | `ocaml-compiler.5.5.2` in the local opam-repository snapshot |
| `gen_ocaml-system_config.ml.in` | `https://raw.githubusercontent.com/ocaml/ocaml/bcb802e851a1391ac6fff957d63b0edbf849225a/tools/opam/gen_ocaml-system_config.ml.in` | `71bcd3d35e28cbf71eda81991c8741268f4b87ced71573b2e75f64f136cebfc1` | `ocaml-system.5.5.2` in `dependencies.opam.export` (SHA-256 and MD5 `093e7bec…`) |

The release's detached OpenPGP signature `opam-2.6.1-arm64-linux.sig` (SHA-256
`8a39418e…fa604ea`, issuer fingerprint `92C526AE50DF39470EB2911BED4CF1CA67CBAA92`)
was fetched on 2026-12-08 and verified on 2026-12-09 (spec Amendment 5). GnuPG
2.5.24 was installed on the Mac with Homebrew. The opam release key was fetched
into the new empty directory `~/fw-pq-inputs/fetch-2026-12-09-opam-key/` from
`https://opam.ocaml.org/opam-dev-pubkey.pgp` (SHA-256
`d6f2efcb9d76fb490db8dd955f5f87d18907cf1b5c286c6c47cb1c1363bf5cb7`, user ID
`opam dev team <opam@ocaml.org>`, fingerprint
`92C526AE50DF39470EB2911BED4CF1CA67CBAA92`). That fingerprint is the
`OPAM_DEV_KEY` in the opam project's `release/sign.sh`, and the official
`ocaml/setup-ocaml` action pins the same URL and fingerprint. In a throwaway
GnuPG home the signature gave `GOODSIG ED4CF1CA67CBAA92` and
`VALIDSIG 92C526AE50DF39470EB2911BED4CF1CA67CBAA92` (made 2026-10-07). GnuPG also
reported `TRUST_UNDEFINED`: no one in a web of trust certified the key, so its
provenance rests on those two published fingerprint pins. `build_stage.py`
repeats the check before every stage build (`verify-signature` runs it alone)
and refuses a different key file, signature file or fingerprint. It stops the
throwaway home's GnuPG daemons with `gpgconf --kill all`.

The key is RSA-4096 and the signature uses SHA-256 (`VALIDSIG` public-key
algorithm 1, hash algorithm 8). That signature only establishes the upstream
provenance of the opam binary. It is not a framework cryptographic choice and
does not conflict with the framework's default post-quantum, no-RSA policy.
The key expires on 2027-02-04 (expiry `1801735600`). After that date GnuPG
reports `EXPKEYSIG`. `build_stage.py` accepts it only when both `VALIDSIG`
fingerprints are the pinned one and the signature's creation time is before
the key's expiry; otherwise it refuses with `opam_signature_after_key_expiry`.
A live run with GnuPG's `--faked-system-time 20270301T000000` got `EXPKEYSIG`
for the 2026-10-07 signature with exit status 0, and the driver accepted it.
A signature made after expiry is refused in the offline tests; it could not be
produced live without the private key. To refresh the key, fetch the new key
into a new empty directory, compare its fingerprint with opam's
`release/sign.sh`, and record its SHA-256 in `artifacts.json` and
`build_stage.py`. The OCaml 5.5.2 source is `ocaml-compiler.5.5.2`'s URL in this
repository snapshot; `ocaml-base-compiler.5.5.2` itself has no source.

**The Linux solve needs one more archive.** An offline solve with the Linux
opam binary inside a `--network none` container (repository snapshot,
`config/opam-repository` overlay and the download cache streamed in) installs
121 packages: the export's 115 without `ocaml-system`, plus
`ocaml-base-compiler.5.5.2`, `ocaml-compiler.5.5.2`, `ocaml-options-vanilla.1`,
`compiler-cloning.enabled`, `eio_linux.1.6` and `uring.2.15.1`. `eio_main`
requires `eio_linux` on Linux, and `eio_linux.1.6` requires `uring`
`>= 2.15.0 & < 2.15.2`. `eio_linux` shares the cached `eio-1.6.tbz`, but
`uring-2.15.1.tbz` is not cached:
`https://github.com/ocaml-multicore/ocaml-uring/releases/download/v2.15.1/uring-2.15.1.tbz`,
`sha256=8fb8af40f2836ce22a8f27249d0b1223e7908eb02fdd4ebab569842144ddc0b1`,
`sha512=077b848b83960326f7a0e5dff74a092c3ad2ddfe890036859260eb96640f2b85f57801c9d8d62a14a22fad87c3105a3c8bef36a42fe4e7374093c569f1b82321`.
Every other source came from the cache. Spec Amendment 5 authorized uring
2.15.1. On 2026-12-09 it was fetched into the new empty directory
`~/fw-pq-inputs/fetch-2026-12-09-uring/` and both pinned digests matched. It is
used only inside the offline stage container. The same probe showed that with every capability dropped, GNU
`tar` cannot restore the archive owner of `spdx_licenses-1.6.0` (uid 1000)
unless it runs with `--no-same-owner`.

### Linux OCaml stage (Task 4)

**Round 0 linked the wrong libpq.** The round-0 stages, built on 2026-12-09
from `6936516586fa`, built a non-SSL libpq 15.20, but the postgresql binding
found the image's `libpq-dev` through pkg-config. Every probe, the deployment
probe, the WAL receiver and `dllpostgresql_stubs.so` therefore had
`NEEDED libpq.so.5` with no RUNPATH. Without `LD_LIBRARY_PATH` they resolved
Debian's `/lib/aarch64-linux-gnu/libpq.so.5` (17.12), which pulls in
`libssl`, `libcrypto`, `libgssapi_krb5` and `libk5crypto`. The round-0 checks
ran with `LD_LIBRARY_PATH` set and did not catch it. Those stages were removed
by exact name after their `artifact=stage` labels were confirmed.

On 2026-12-09 (fix round 1) `test/pq_containers/build_stage.py` built both
stages from revision `8c4e7b450e1e6078094038e4fa5d0fb04ce0a7e2`. The streamed
`git archive` had SHA-256
`5821dfab93fbdba837c2d63cd7c9d358f98b1d34b954685943c06933d1ee5c03`. The source
digest of `stage_manifest.SOURCE_PATHS` was
`59cc90a0d98875ce0ec8429a9c49d0823169978429d57aeec5a4764af0d6f60f`. Each build
ran in one offline container with every capability dropped and none added
back, and with `TAR_OPTIONS=--no-same-owner`. Before each build the driver
checked three things: the opam signature, the opam-repository snapshot
(`e7860027…841f`) and the download-cache listing (`02f8a328…c055`; 89 files and
73 links) against their pins. Each build took about 9 minutes (dev 01:34–01:43,
release 01:43–01:52). Inside the container each build:

- built libpq 15.20 without OpenSSL and added `-Wl,-rpath` to its `libpq.pc`.
  With `PKG_CONFIG_LIBDIR` set to that directory alone, `pkg-config --libs libpq`
  named the stage libpq with its RUNPATH;
- installed 121 opam packages offline with OCaml 5.5.2, dune 3.25.0 and
  `postgresql.5.4.0+framework1`. It then required `dllpostgresql_stubs.so` to
  load the stage libpq with no `LD_LIBRARY_PATH`;
- checked that a planted partial match and a degraded match fail as warning 8
  and warning 74 errors;
- installed the five packages and passed `check_router_types.py`,
  `check_operator_install.py` and `check_driver_install.py` in native and
  bytecode code, with no `LD_LIBRARY_PATH` set anywhere;
- built the probes and required every probe and tool to pass `ldd` with no
  `LD_LIBRARY_PATH`. The five probes, the deployment probe, the WAL receiver
  and the bytecode stubs load `libpq.so.5` from
  `/opt/framework-stage/libpq/lib`, and no file loads `libssl`, `libcrypto`,
  `libk5crypto` or `libgssapi`.

The read-only VERIFY repeated the linkage checks before sealing. An
independent read-only container then ran `readelf -d` and `ldd` on both volumes.
It found `RUNPATH /opt/framework-stage/libpq/lib` and
`libpq.so.5 => /opt/framework-stage/libpq/lib/libpq.so.5` for all eight libpq
users in each profile, and no Debian libpq, SSL or GSSAPI library.

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-8c4e7b450e1e-dev` | `9d5e60c8e849583fb86c54486d9a72e9133f9177af9014a6347bc952efbc072a` |
| `fw-pq-stage-8c4e7b450e1e-release` | `4c3c6337e50b004ffef29a892d27d1202ead971bfd88c5dd27f181a65e5de055` |

The libpq digest is `49d4bbc3…8859`, the same as round 0. It and the digests
of the helper, relay, tools and probes are pinned in
`test/pq_containers/artifacts.json` under `stages`. A stage is bound to its
source digest rather than to one commit. The commit that records these pins
changes only `artifacts.json` and documentation, so the stages stay valid
after it.

Live preflight checked the binding on 2026-12-09 (residual
`noowners-socket`). It ran in a scratch clone at `8c4e7b45` plus the recording
commit, with a lib/ change from another commit cherry-picked for one case:

| Checkout state | Result |
|---|---|
| Build revision plus the recording commit | `READY` |
| The same, pins without `"kind"` | `READY`; both stages still got the full stage check |
| An untracked file under `lib/` | `stage_source_dirty:stage-dev` |
| A documentation-only commit on top | `READY` |
| A later commit that changes `lib/` | `stage_revision_mismatch:stage-dev` |
| The same, pins without `"kind"` | `stage_revision_mismatch:stage-dev` |

Before the stages were recorded on `main`, other work committed changes under
`lib/` (`c929b071`). At the `main` checkout, preflight therefore refuses these
stages with `stage_revision_mismatch`, as designed. A qualification run
rebuilds them at the revision it qualifies.
#### Fix round 2: whole-tree binding and the ELF sweep

The round-1 binding digested only selected paths, `stage_manifest.SOURCE_PATHS`.
The build streams the whole `git archive` and runs dune at the root, so several
changes escaped it:

- the root README;
- the installed operator guide, `docs/verification/pq-postgres-sql-server-guard.md`;
- `.gitattributes`;
- `dune-workspace`;
- dune install stanzas outside those paths.

Its dirty check, `git status`, also missed skip-worktree files, assume-unchanged
files and ignored files. Since round 2, a stage is bound to the whole revision
tree minus `stage_manifest.EXCLUDED` (see `docs/development.md`). The working
tree is compared through a temporary index and object directory. Both the
build and VERIFY sweep every dynamic ELF object in the stage.

On 2026-12-09 both stages were rebuilt from revision
`7ab1300c8d2e6f22bfd7982a2aa8ef4194c9e1bc`. The details:

- the archive SHA-256 is `2affc7c31d2813e62a9c9875532975c7400c89397899e12dea8ac70998752d46`;
- the driver checked that the archive equals the tree before streaming it;
- the source digest is `11dd582cf1fb20a290a2a5b0c022c7f9ae1b225c001cff928753d72f3f002739`, with the exclusion list `.github/`, `.internal/`, `docs/`, `test/pq_containers/artifacts.json`;
- dev took 02:54–03:05 and release 03:05–03:14;
- the build's ELF sweep covered 289 dynamic ELF objects per profile, and VERIFY's covered 271, after the build tree was removed. None loaded `libssl`, `libcrypto`, `libk5crypto` or `libgssapi`, and none loaded a libpq outside the stage;
- the libpq digest is unchanged (`49d4bbc3…8859`).

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-7ab1300c8d2e-dev` | `02f71a8ee0bc1f61d88ad54f0c41f875efb03518a9b2c5c3b74146d4a518ad7c` |
| `fw-pq-stage-7ab1300c8d2e-release` | `e66db3013e2bc9959a0830789ad5b11e2b2028a8fe0e5936be9b20ddb791f181` |

The round-1 volumes `fw-pq-stage-8c4e7b450e1e-{dev,release}` and the unpinned
native volume `fw-pq-native-55d3d7334a6f817e` were removed by exact name after
their labels were confirmed.

Live preflight ran in fresh local clones at `7ab1300c`, with the recording
commit cherry-picked (`d4716c81`, the same change as `b9de6712`; residual
`noowners-socket`). On `main`, other work committed `c7212e45` and `c76b6a7d`
between the two commits. The full results are listed in the Task 4 fix round 2
record. At the recording commit, after a commit that changed only
`docs/development.md`, and after one that changed only `.github/` and the
design spec, both stages were `READY`. Each of these commits was refused with
`stage_revision_mismatch`:

- a change to the installed operator guide;
- a change to the README;
- a `.gitattributes` `export-ignore`;
- a `dune-workspace`;
- an install stanza in `examples/`;
- a symlink under `docs/`;
- a gitlink under `lib/`.

Each of these changes in the working tree was refused with `stage_source_dirty`:

- a changed skip-worktree file;
- a changed assume-unchanged file;
- a file hidden by `.git/info/exclude`;
- a file hidden by an untracked `.gitignore`.

At the `main` checkout, other work's later commits and uncommitted edits
refuse these stages, as designed.

#### Fix round 3: fail closed on what the binder does not model

Round 2 bound a document under `docs/` only when a dune file named it in a way
the binder parsed. A review found five constructs that made dune read an
unbound document while the source digest stayed the same:

- an `include` (stanza or `deps`), whose file was bound but not scanned;
- a bound link into `docs/`;
- dune string escapes such as `\x2e`, `\047` and a line continuation;
- a variable inside a path word, such as `../docs/%{profile}.sexp`;
- an `%{env:NAME=default}` default.

None occurs in the repository. Since round 3 the binder refuses each of them,
and every other construct it does not model, as `stage_source_unmodelled`
(see `docs/development.md`). The dirty check hashes raw bytes with no filter,
and lists ignored files outside `.` and `_` directories. The archive check
refuses converting attributes, and the ELF sweep refuses a link that leaves the
stage. The repository's 264 dune-family files and its links (none) pass.

On 2026-12-09 both stages were rebuilt from revision
`30529c6790febe9b75500c2963b559400c2969f6`. The details:

- the archive SHA-256 is `80e96fc46ddeda22368240420dc93e8468aaacb60c359bab3a389b1b6f92a714`;
- the source digest is `0dd4c8ea29a1ec1d5af23ae211e8150dcb54aa20240f84b6bbf3137091025bc1`, with the same exclusion list;
- the build's ELF sweep covered 289 dynamic ELF objects per profile, and VERIFY's covered 271. None loaded `libssl`, `libcrypto`, `libk5crypto` or `libgssapi`, none loaded a libpq outside the stage, and no link left the stage;
- the libpq digest is unchanged (`49d4bbc3…8859`).

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-30529c6790fe-dev` | `b68a012197fc99c13e8c82b44ea340302e343ede783065fb994d85d7be4e36a8` |
| `fw-pq-stage-30529c6790fe-release` | `070a063637fa7e88c3b09f7739b3f0470362b40b175855662002d6ba194c2208` |

Live preflight ran in fresh local clones at `30529c67` with the recording
commit cherry-picked (residual `noowners-socket`). The results are in the Task
4 fix round 3 record. At the recording commit, and after a commit that changed
only documents, both stages were `READY`. Each reviewer escape committed under
`lib/` was refused with `stage_source_unmodelled`. An ignored `lib/core/_proof.ml`
(`git status` empty) and a change behind a clean filter were refused with
`stage_source_dirty`. Here `git status` also showed the filtered file; the
case it misses, a filter returning `HEAD`'s bytes, is covered offline.
An unparsable dune file in the working tree was refused with
`stage_source_unmodelled`. At the `main` checkout, other work's later commits
refuse these stages, as designed. The round-2 volumes
`fw-pq-stage-7ab1300c8d2e-{dev,release}` were removed by exact name after
their labels, their use and the pins were checked.

#### Fix round 4: bound to everything but the record files

The round-3 review found four more ways for dune to read an excluded document
while the digest stayed the same: a `chdir` that re-bases the paths below it,
a `%{lib:pkg:../../…}` file part, an `env-vars` value feeding `%{env:P=}`, and
a `%{read-lines:…}` of a generated file in `deps`. None occurs in the
repository. Spec Amendment 6 therefore stops excluding directories. A stage
is now bound to the whole revision tree except the regular files at two
paths: this record and `test/pq_containers/artifacts.json`. `docs/`,
`.github/` and every other path are bound. A commit that changes any of them
needs a new stage. The binder still refuses constructs it does not model, and
now also refuses each of the four constructs and any file-producing stanza
that names or covers a record file (see `docs/development.md`). The
repository's 265 dune-family files and its links (none) pass. These checks
refuse only what a dune file states. A build program that opens a path it
builds itself is not modelled.

On 2026-12-09 both stages were rebuilt from revision
`53d7a7afefa3916fb64de8eabef21012095df529`. The details:

- the archive SHA-256 is `69a9f9252bdb699fbc34f811a71184abdb2e45c201b41612ffd61aff1a6905e8`;
- the source digest (format 3, exclusion list of the two record files) is `e6be5da73c27df9359bf38be071a0a727b697fa0d766f1163be9bf7ef37652d8`;
- the build's ELF sweep covered 289 dynamic ELF objects per profile, and VERIFY's covered 271. None loaded `libssl`, `libcrypto`, `libk5crypto` or `libgssapi`, none loaded a libpq outside the stage, and no link left the stage;
- the opam signature was `VALIDSIG 92C526AE50DF39470EB2911BED4CF1CA67CBAA92`;
- the libpq digest is unchanged (`49d4bbc3…8859`).

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-53d7a7afefa3-dev` | `b3f7169c02862ae87a3f6093578e3e7a6e422082bdd0ffe5850013a3e427d70a` |
| `fw-pq-stage-53d7a7afefa3-release` | `f30e7b6c95266535b56d2ce1a9e401fffba891a651278e6ca340b804f1de9375` |

The round-3 result above, that a commit changing only documents kept those
stages `READY`, no longer holds for these stages: such a commit now refuses
them with `stage_revision_mismatch`.

Live preflight ran in fresh local clones at `53d7a7af` with the recording
commit `96f25176` cherry-picked, because another commit landed between them
(residual `noowners-socket`). The results are in the Task 4 fix round 4
record:

- at the recording revision, after a commit changing only both record files,
  and with an ignored `.internal/` in the working tree, both stages were
  `READY`;
- a commit changing only `docs/development.md`, and one changing only
  `.github/`, refused them with `stage_revision_mismatch`, as did a plain
  `copy` of a new document under `docs/`;
- each round-3 review construct committed under `lib/` (two `chdir` forms, a
  `%{lib:…}` path, `env-vars` feeding `%{env:…}`, and a generated
  `%{read-lines:…}` in `deps`) was refused with `stage_source_unmodelled`, as
  were a producing rule naming this record and a `copy_files` glob over
  `test/pq_containers/`;
- at the `main` checkout, other work's later commits refuse these stages, as
  designed.

The round-3 volumes `fw-pq-stage-30529c6790fe-{dev,release}` were removed by
exact name after their labels, their use and the pins were checked.

#### Fix round 5: empty prefixes, root variables, install trees and aliases

The round-4 review found that the binder resolved an empty token to no path.
A glob with an empty directory prefix (`*.json`, `*`, `{a,b}.json`) and a root
variable alone (`%{workspace_root}`, `%{project_root}/`) therefore covered a
record file unseen. The reviewer showed that a stage built with such a stanza
kept its source digest when only the record files changed, and that dune
installed `artifacts.json` into the `framework-core` share directory. The
binder now reads an empty token as the stanza's own directory and a root
variable alone as the root. It treats the install fields `source_trees` and
`dirs` as trees, and refuses a file-producing stanza that depends on an
alias, because building it would run that alias's actions. Only the root as a
plain `run` argument is still exempt. `test_stage.py` now checks a table of
every dune field that takes a path against each token shape that names or
covers a record (4,894 rows, see `docs/development.md`). The pinned dune 3.25
accepted 1,704 of those rows, and 281 of them put a record file into
`_build`. The binder refuses all 281, and no row it accepts put a record file
there. The repository's 265 dune-family files and its links (none) pass.

On 2026-12-09 both stages were rebuilt from revision
`88020f8d2e403fd906070feb1a4a58c09cc197a2`. The details:

- the archive SHA-256 is `d0fb68582d64a3b265605405af7a93538fcaa5c45274ee924add43f016899cda`;
- the source digest (format 3, exclusion list of the two record files) is `8e0c1c9f0bc2357a058a443ae10c2ecaa0d646eb93970aecdfe5389db24aeb2f`;
- the build's ELF sweep covered 289 dynamic ELF objects per profile, and VERIFY's covered 271. None loaded `libssl`, `libcrypto`, `libk5crypto` or `libgssapi`, none loaded a libpq outside the stage, and no link left the stage;
- the opam signature was `VALIDSIG 92C526AE50DF39470EB2911BED4CF1CA67CBAA92`;
- the libpq digest is unchanged (`49d4bbc3…8859`).

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-88020f8d2e40-dev` | `160711927b6e860a50d41311f2f7dba4d85427c66a666ff5f614aa7b16793d4e` |
| `fw-pq-stage-88020f8d2e40-release` | `14ac3eedb89dd3f43d9f9593a5867628ca213ac200b389e870a2947fa8b5f5e4` |

Live preflight ran in fresh local clones at the recording commit `cb3bcc51`,
whose parent is `88020f8d` (residual `noowners-socket`). The results are in
the Task 4 fix round 5 record:

- at the recording revision, and after a commit changing only both record
  files, both stages were `READY`;
- a commit changing only `docs/development.md` refused them with
  `stage_revision_mismatch`, as did a plain `copy` of `docs/development.md`
  under `lib/core/`;
- each round-4 review construct, committed, was refused with
  `stage_source_unmodelled`: in `test/pq_containers/dune` a `glob_files *.json`
  dependency, an install of `(glob_files *.json)` and `(copy_files (files *))`;
  a new `docs/verification/dune` installing `(glob_files *.md)`; in
  `lib/core/dune` a `source_tree` of `%{workspace_root}` and of
  `%{project_root}/`, a `glob_files_rec` of `%{workspace_root}/**.json` and an
  install of the `source_trees` `%{workspace_root}` and `../..`; at the root an
  install of the `source_trees .` and of the `dirs .`; and producing rules
  depending on `(alias_rec runtest)` and on
  `(alias test/pq_containers/runtest)`;
- at the `main` checkout, other work's later commits refuse these stages, as
  designed.

The round-4 volumes `fw-pq-stage-53d7a7afefa3-{dev,release}` were removed by
exact name after their labels, their use and the pins were checked.

#### Fix round 6: record files absent from the build tree

The round-5 review found that a `dune` file in OCaml syntax, one starting
with `(* -*- tuareg -*- *)`, is run by dune 3.25 as an OCaml program, while
the binder read it as a comment-hidden atom. Its probe copied `artifacts.json`
into `framework-core.install`, and the source digest did not change when only
the record files changed. The user chose to close this class structurally
(spec Amendment 7). The stage build now removes both record files from the
extracted archive before any build step. It verifies their absence then,
again before dune first runs, after the last build step, and in VERIFY on the
sealed stage's copy of the source tree. A record path that is a link or a
directory, or a record directory that is a link, fails the build. The
manifest (schema 4) and the pin record `source_records_absent`. The binder
also refuses a dune-family file that starts with the tuareg marker or holds
`(*` anywhere; none of the repository's 265 dune-family files does.

Run through the pinned dune 3.25 in a scratch project, the review's probe
installed `artifacts.json` into the `framework-core` share directory while the
records were present. After the build's own removal step it failed with
`Error: No rule found for test/pq_containers/artifacts.json`, and no record
content reached `_build`. With the records removed, the real tree built every
stage target (the five `.install` files, the driver and generation probes,
`bin/policy_main.exe`) and `@all` in dev and release. Only
`@test/pq_containers/runtest`, which the stage never builds, fails, because
its rules read `artifacts.json`.

On 2026-12-09 both stages were rebuilt from revision
`e93f505fd01eb649a96a2dc9f29759edfab75d28`. The details:

- the archive SHA-256 is `b71cc1bbcb5271937871d06e23c645772641c2b49d3c7245a789b708c1d98c44`;
- the source digest (format 3, exclusion list of the two record files) is `ce0d2018d99f7a07f66db342d05888d05ae94dc2ef66509a759e63461c6d2fca`;
- each build reported the record files absent from the extracted tree and after the last build step, and VERIFY reported them absent from the stage source tree;
- the build's ELF sweep covered 289 dynamic ELF objects per profile, and VERIFY's covered 271. None loaded `libssl`, `libcrypto`, `libk5crypto` or `libgssapi`, none loaded a libpq outside the stage, and no link left the stage;
- the opam signature was `VALIDSIG 92C526AE50DF39470EB2911BED4CF1CA67CBAA92`;
- the libpq digest (`49d4bbc3…8859`) and the helper, relay, tool and probe digests are unchanged from round 5.

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-e93f505fd01e-dev` | `aba7ccc40e945f0e9d5de03b3186d780827c61db721c6b55d8914f25d9bf30fc` |
| `fw-pq-stage-e93f505fd01e-release` | `a2125333a44c7934055f9252eac81297068fe087b76abbced68d1711e1a8c846` |

A dev build of a scratch revision holding the review's probe, with the OCaml
refusal switched off in its own `stage_manifest.py`, failed inside the
container with `Error: No rule found for test/pq_containers/artifacts.json`
(`build_failed`), and its output volume was removed. Other work landed
between `e93f505f` and the recording commit `21afa6b2`, so live preflight ran
in fresh local clones of `e93f505f` with `21afa6b2` cherry-picked, a tree that
differs from `e93f505f` only in the two record files (residual
`noowners-socket`):

- at the recording revision, and after a commit changing only both record
  files, both stages were `READY`;
- the review's probe committed as `lib/leak/dune` was refused with
  `stage_source_unmodelled`;
- a commit changing only `docs/development.md` refused them with
  `stage_revision_mismatch`;
- at the `main` checkout, other work's later commits refuse these stages, as
  designed.

The round-5 volumes `fw-pq-stage-88020f8d2e40-{dev,release}` were removed by
exact name after their labels, their use and the pins were checked.

#### Fix round 7: no archive file in the build container

The round-6 review found that the round-6 build still copied the whole
`git archive` into the container as `/stage-inputs/source.tar`, readable for
the whole build. A committed generator (`lib/leak2`: an executable whose rule
writes its output to `leaked.txt`, installed into `framework-core`) opened
that file, walked its tar headers and printed `artifacts.json`; the sealed
stage held the record byte for byte. The round-6 statements that nothing in
the stage build reads a record file were therefore false.

The archive is no longer copied. The driver streams it into the build
script's standard input. The script tees the stream into `sha256sum`
through a FIFO and into GNU `tar`, which extracts it with the two record
members left out. Standard input is then `/dev/null`, and the stream's
SHA-256 must equal the archive's before any build step. Before streaming,
the driver refuses a record path that is not a regular file
(`record_not_regular`) and a copied input that is the archive or a record
file (`record_in_inputs`). The build first checks its mount table and its
network. After the extraction, before dune first runs and after the last
build step it scans every regular file outside `/proc`, `/sys` and `/dev`
for a copy of the archive or a record file (by SHA-256), for any
uncompressed tar in `/stage-inputs`, and for an uncompressed tar elsewhere
that holds a record member or cannot be read.

The other channels were audited on 2026-12-09 (read-only containers of the
build image, `--network none`):

| Channel | Status |
|---|---|
| `/stage-inputs` | opam binary, pinned opam-repository snapshot and download cache, compiler and uring sources, package list from `dependencies.opam.export`, revision, build script and manifest. No archive; the driver refuses a copied file with the archive's or a record's digest. 90 snapshot and cache files (83 readable as tar, members and contents searched) hold no record copy, record path or record name. |
| Standard input | The archive stream only, consumed by `tee` before any build step, then `/dev/null` (docker `StdinOnce`). |
| Mounts | Inputs and native volumes read-only, the new empty stage volume, and the engine's `/proc`, `/dev`, `/sys`, `/etc/hosts`, `/etc/hostname` and `/etc/resolv.conf`. The build refuses any other mount; no mount of the host home directory reaches the container. |
| Network | `--network none`; the build refuses an interface other than `lo`. opam installs from the copied cache, libpq from the inputs volume. |
| Environment and arguments | The image's `PATH`, `TAR_OPTIONS`, `HOME`, `HOSTNAME`. `/proc/1/cmdline` holds the script path, profile, revision, the archive and source digests and the two record digests. |
| Labels | A random cleanup token and the volume's artifact and recipe labels. |
| Image | `buildpack-deps:trixie` (`sha256:53cc1464…48fb`), 4 layers, no repository copy: 26,041 files with no record copy or raw tar, and no file naming a record or a stage volume. |
| Inputs and native volumes | Included in that scan; no record copy, record file or `dune-project`. |

In the image, a containerised run of the round-7 functions with the real
`sh`, `tee`, `sha256sum` and GNU `tar 1.35` on `git archive HEAD` extracted
the tree without either record, left no FIFO or digest file and passed the
scan. A wrong expected digest failed with `the streamed source archive is
not the pinned git archive`.

The review's generator was rebuilt at probe revision `82908616` (on top of
`08ecc5b5`), widened to look for `/stage-inputs/source.tar`, any
uncompressed tar under `/stage-inputs` and PID 1's standard input. The dev
stage built and sealed (`65d6382f…7276`). Its installed `leaked.txt` reads
`NO RECORD FOUND`, and a scan of the sealed stage found no copy of either
record file or of the archive. The probe volume was removed.

On 2026-12-09 both stages were rebuilt from revision
`08ecc5b50f75b9b9934efe3da995c3f1bb4df1bf`:

- the archive SHA-256 is `b1ca06789bd4bdcaff05ef91aadb2c9a52633bf3058204779dea870a9c71f483`;
- the source digest is `c9695b11932e5b3ad7a3c9d1c3a6de8fd23db51ab062d50347dbd7cf2c1f97ca`;
- each build reported its mounts and network, the streamed archive's digest, the records absent, and no archive or record copy in 28,305, 88,516 and 89,463 files at the three scans (none unreadable);
- the build's ELF sweep covered 289 dynamic ELF objects per profile, VERIFY's 271, with no SSL or GSSAPI library, no libpq outside the stage and no link leaving it;
- the opam signature was `VALIDSIG 92C526AE50DF39470EB2911BED4CF1CA67CBAA92`;
- the libpq digest and the helper, relay, tool and probe digests are unchanged from round 6.

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-08ecc5b50f75-dev` | `26f462c5fc727493fd4b6a253ec77963964f1c4840e5b80c6ded3c3f26d45a8f` |
| `fw-pq-stage-08ecc5b50f75-release` | `de2ee05cc750cc19f5c1a8e360332401226ee8b09692b68a9aaa354539171239` |

Live preflight ran in fresh local clones of `08ecc5b5` with the recording
commit cherry-picked (residual `noowners-socket`):

- at the recording revision, and after a commit changing only both record
  files, both stages were `READY`;
- a commit changing only `docs/development.md` refused them with
  `stage_revision_mismatch`, and so did the review's `lib/leak2` generator;
- the round-5 review's OCaml-syntax probe committed as `lib/leak/dune` was
  refused with `stage_source_unmodelled`.

What remains trusted: the host-side production and check of the archive
(`git archive`, `check_archive`, `record_digests`), the stream through the
engine, the image's `sh`, `tee`, `sha256sum`, GNU `tar` and its exclusion,
the image's `python3` that runs the scan, and the source digest. The scan
finds whole-file copies and tars, not record fragments inside other files;
their absence follows from the stream never being written.

The round-6 volumes `fw-pq-stage-e93f505fd01e-{dev,release}` were removed by
exact name after their labels, their use and the pins were checked.

#### Fix round 8: the secondary checks pinned by behaviour

The round-7 re-review found that several of the secondary checks were
pinned only by the text of the build script, and that one of them claimed
more than it enforced. The round-7 mount check accepted any mount point
under `/proc`, `/dev` and `/sys`: a fabricated mount table with a host
directory bind-mounted at `/dev/home` passed. The scan also skipped `/dev`,
so the round-7 statement that the build refuses any other mount (the
"Mounts" row above) held only outside those three trees. The extracted tree
was not checked either. A `tar` that wrote 7 of 2,167 files and exited 0
passed, because the rest of the stream was drained and its digest still
matched.

Since fix round 8:

- the mount check allows each mount only by its path, file system type and
  root (and source or device where noted below), as seen in the real build
  container under colima:
  - the `overlay` root;
  - `proc` at `/proc` and the engine's read-only `proc` submounts
    (`/proc/bus`, `/proc/fs`, `/proc/irq`, `/proc/sys`,
    `/proc/sysrq-trigger`);
  - the engine's masks: a read-only `tmpfs` mounted from its own root (not
    checked to be empty, and its device is not compared), or the `/dev`
    tmpfs's `null` (same device as `/dev`);
  - `tmpfs` at `/dev` and `/dev/shm`, `devpts` at `/dev/pts`, `mqueue` at
    `/dev/mqueue`;
  - `sysfs` at `/sys` and `cgroup2` at `/sys/fs/cgroup`;
  - the three engine volumes and the engine's `/etc/hosts`,
    `/etc/hostname` and `/etc/resolv.conf`, all from one device and on no
    host share.

  A mount at any other path fails the build. At those paths a mount fails
  when its type, source or root differs; the device of the engine's own
  mounts and of the masked directories is not compared. The real table has 27 mounts, and
  every build logged that they passed;
- the scan covers `/dev` and skips only `/proc` and `/sys`;
- the driver computes a listing digest of the archive minus the record
  members: every directory, every file with its SHA-256 and owner-execute
  bit, and every link with its target. The build lists the extracted tree
  and must reach the same digest before any build step.

In the image, with the stage container's arguments and volumes,
`git archive` of `4107bb95` gave these results:

- real GNU `tar` extracted 2,167 files to the expected tree digest,
  without either record;
- the review's partial `tar` wrapper failed with `the extracted tree is not
  the archive without the record files`;
- a `tar` exiting 2 after the whole tree failed the build;
- the real mount table passed.

Behavioural offline tests now kill the review's surviving mutants: `exec <
/dev/null` disabled, the scan skipping `/etc`, `/root`, `/home` and `/run`,
the copied-inputs digest guard disabled, `COPY_DIGESTS` overwritten so that
record digests are not scanned for, `/tmp` allowed as a mount and `tar`
failure masked. All 26 mutants of the round-8 checks are killed.

`/proc/1/cmdline` of the build container holds the two record files'
SHA-256 digests, as it holds the archive digest. A build step can read them
and put them in a stage. They identify the recorded files but reveal none
of their content.

On 2026-12-09 both stages were rebuilt from revision
`5d7e6e52b08650f01d13be4a721162d7a19d3ab0`:

- the archive SHA-256 is `235e7f13e6deb830b333288d7cfe576d4d294070132abf3ca6a4f5ca0f173f66`;
- the source digest is `f7b9b5fcf2a30c28a990936ba3945bdb52d70a4049904a9847fab6b840be4c98`;
- the extracted tree digest is `05b0e65d8a3c9fe1bfd8d3cd06ca0dd651e495d93692f5b7df0e381aa835e430`;
- each build reported its 27 engine mounts and network, the streamed
  archive's digest and tree, the records absent, and no archive or record
  copy in 28,305, 88,516 and 89,463 files at the three scans (none
  unreadable);
- the build's ELF sweep covered 289 dynamic ELF objects per profile and
  VERIFY's 271, with no SSL or GSSAPI library, no libpq outside the stage
  and no link leaving it;
- the opam signature was `VALIDSIG 92C526AE50DF39470EB2911BED4CF1CA67CBAA92`;
- the libpq digest and the helper, relay, tool and probe digests are
  unchanged from round 7.

| Volume | Sealed tree SHA-256 |
|---|---|
| `fw-pq-stage-5d7e6e52b086-dev` | `7df9d8e95efac0a34b8c7c7a7c819b76f7c8dc5e9ef06d1738ae5b5c425a628e` |
| `fw-pq-stage-5d7e6e52b086-release` | `8147073a63482388f4b85d631ed4b630fc481647a1c1a8370abe9ce729ddac38` |

The round-7 review's generator (`lib/rr7probe`, unchanged) was committed
at probe revision `4811bbcc`, on top of `5d7e6e52`, with a canary line added
to this record. It searches the filesystem, `/dev` included, every process's
command line, environment and file descriptors, and the network. The dev
stage built and sealed (`c9668061…b223`). Its installed `rr7-probe.txt`
reports 89,141 files scanned and `TOTAL HITS 0`. A search of all 34,529
files of the sealed volume found neither marker. The probe volume was
removed.

Live preflight ran in fresh local clones of `main` at the recording commit
(residual `noowners-socket`):

- at that commit, and after a commit changing only both record files, both
  stages were `READY`;
- a commit changing only `docs/development.md`, and one adding
  `lib/rr8.txt`, refused them with `stage_revision_mismatch`;
- the round-5 review's OCaml-syntax probe, committed as `lib/leak/dune`,
  was refused with `stage_source_unmodelled`.

What remains trusted: the host-side production and check of the archive
(`git archive`, `check_archive`, `record_digests`,
`extracted_tree_digest`), the stream through the engine, the image's `sh`,
`tee`, `sha256sum`, GNU `tar` and its exclusion, the image's `python3`
(which runs the mount check, the tree listing and the scan) and the source
digest. A `tar` that wrote a record and then deleted it would not be
detected. The scan finds whole-file copies and tars, not record fragments
inside other files.

The round-7 volumes `fw-pq-stage-08ecc5b50f75-{dev,release}` were removed by
exact name after their labels, their use and the pins were checked.

### postgres-02 container hosts (Task 5)

On 2026-12-09 `test/pq_containers/build_stage.py` built both stages from
`e8cd40a8`, which adds the standby reader, standby fence, tenant standby and
router bridge probes (manifest schema 5): `fw-pq-stage-e8cd40a84dd4-dev` (sealed tree
`d6457449…f81c`) and `fw-pq-stage-e8cd40a84dd4-release`
(`02cf0007…3957`). Each build logged `PASS stage-build`
with residual `noowners-socket`.

`test/pq_containers/hosts_postgres02.py --profile dev` and `--profile release`
then each ran after a `READY` preflight. Each created `host-a`
(172.30.249.10), `host-b` (172.30.249.11) and `app` (172.30.249.12) from the
build image's exact ID. The three are containers inside one colima Linux VM;
they share its kernel, engine and disk and are not independent machines. Each
container passed its isolation checks: one network at its address, no
published port, no IPv4 or IPv6 default route, a kernel refusal for TEST-NET,
exactly its expected volume mounts (no bind mount, the native and stage
volumes read-only, Host A's socket volume read-only in `app`), no engine
socket and the run's label. Both runs ended
`PASS postgres02-container-hosts <profile> 10/10 residual=noowners-socket`
with the same outcomes:

- R1: the `Fresh` read ran on Host A over its co-located socket as
  `fw_primary_reader`, and the `May_lag` reads ran on Host B over v5 PQ TLS
  as `qualification_replica`. Each read appears once in its own server's
  log and not in the other's. The v4 guard admits PQ TCP to Host A only from
  Host B, so `app` has no TCP route to Host A;
- R2: with Host B's replay paused after it had received the write, `Fresh`
  saw the marker and `May_lag` returned none. After replay, `May_lag` saw it.
  The write ran once on Host A, no INSERT reached Host B, and the primary
  reader's INSERT was refused with 42501;
- R3: an app-local gate withheld the COMMIT acknowledgement after the INSERT.
  The admin channel saw the row on Host A, then the gate dropped the
  connection. The result was `Commit_unknown` after one callback, and Host
  A's log has exactly one INSERT, so nothing was retried;
- R4: ten logins. Only the excluded admin `fw_admin` is a superuser, and only
  `fw_wal_receiver` has REPLICATION. The others have no CREATEROLE,
  CREATEDB, BYPASSRLS, CREATE on the database or schema, table ownership,
  grant option, or TRUNCATE, REFERENCES or TRIGGER, and reader logins hold
  SELECT only. Host B's replayed catalog is identical;
- R5: `Tenant_notes` bound to tenant 1 as `fw_fence_writer` on Host A's
  socket created, updated, found and removed its row. Update and remove of
  tenant 2's row returned false and left it unchanged. A repository bound
  to tenant 2 was refused on use. A binding revocation during an open unit
  waited on the binding lock until the unit committed, and the next write
  gave `Unsafe_role`;
- R6: through the v5 tenant reader on Host B, the reused checks passed: lag,
  RLS (tenant 2's row absent), OID, delegable grant, binding and generation
  refusals, and the fence refusing an unreplayed write until replay;
- R7: Host A logged 4 TCP sessions, all from 172.30.249.11 (2 admitted by the
  guard, 2 refused). Host B logged 20, all from 172.30.249.12 (16 admitted,
  4 refused). Each receipt was matched by the session field of the log
  prefix. Only Host A's 172.30.249.10:55432 and Host B's
  172.30.249.11:5432 listen; `app` listens on nothing except the engine's
  loopback DNS resolver at 127.0.0.11, which is present in every container;
- R8: after the WAL revocation, with Host A stopped, `Fresh` failed and
  `May_lag` was served once by Host B. With Host B stopped, `May_lag` failed
  and `Fresh` was served once by Host A. There was no lookup on the other
  endpoint in either case. Promoted Host B refused the existing session and
  a fresh one;
- R9: 11 outputs of `framework-pq-deployment-probe
  --authorized-private-standby-read-only` and `--check-private-standby`
  matched `docs/pq-postgres-private-standby-output-v1.schema.json`. They
  include `paused` and `caught_up`, the wrong-approval refusal with no
  connection, the wrong role and OID refusals, the temporary `UPDATE` grant,
  the lag control and the CLI deadline. `--check-config` and
  `--authorized-read-only` do not apply, because they need operator TCP
  connectors to Host A;
- R10: both hosts report the same `pg_control_system()` identifier, timeline 1.
  Host A's `pg_stat_replication` shows the sender streaming to 172.30.249.11
  over TLSv1.3 with `TLS_AES_256_GCM_SHA384`. Host B's `pg_stat_wal_receiver`
  shows its receiver streaming from the relay's local socket directory
  (`/qa/relay-local`), and the relay dials 172.30.249.10:55432.

The reused fixture covered the other negatives:

- a SQL certificate crossed with the WAL CA was refused;
- the `/24` HBA rule gave `relay_refused` with no `START_REPLICATION`;
- the revoked generation gave `generation_refused`;
- the ungranted column gave 42501.

Before cleanup each run read 26 secret items (private keys, bundles and the
admin password file) into memory only. None of them, no PEM private-key
marker and no password-file line appeared in the run's 5,588 characters of
output. Cleanup removed only the run's labelled containers, bridge and
volumes.

#### Fix round 1: the primary through its co-located socket (Amendment 8)

The Task 5 review found that `app` never reached Host A over TCP, while the
rows required it. The reviewed Host A guard admits PQ TCP only from Host B,
and it is unchanged. The user decided on 2026-12-11 that `app` reaches Host A
only through its co-located socket (spec Amendment 8). PostgreSQL TCP is
qualified only from `app` to Host B and between the hosts. Over TCP, this run
therefore does not exercise the R1/R2 primary path, R9's `--check-config` and
`--authorized-read-only`, or an app → Host A session for P1.

On 2026-12-11 `test/pq_containers/build_stage.py` built both stages from
`b4001436`: `fw-pq-stage-b40014361ee9-dev` (sealed tree `11f77891…5380`) and
`fw-pq-stage-b40014361ee9-release` (`d80f5d07…eff3`). Each build logged
`PASS stage-build` with residual `noowners-socket`. The superseded
`fw-pq-stage-e8cd40a84dd4-*` volumes were then removed by exact name.

`hosts_postgres02.py --profile dev` and `--profile release` each ran after a
`READY` preflight. The three hosts are again containers inside one colima
Linux VM, not independent machines. Both runs ended
`PASS postgres02-container-hosts <profile> 10/10 residual=noowners-socket`,
with the same row outcomes. The changes from the earlier runs:

- R1 also reads `pg_is_in_recovery()` on both hosts: Host A is not in
  recovery and Host B is;
- R3: after `Commit_unknown`, a fresh `Fresh` read as `fw_primary_reader`
  observed the committed row;
- R4: Host A now has eleven logins, including `fw_admin` and
  `fw_wal_receiver`, because a dedicated migration owner,
  `fw_migration_owner`, was added. It is peer-mapped on Host A's sockets with no TCP rule. It ran the application
  migrations (`fw_route_marker` and the Kit tenant schema), owns those
  tables, is the only login that may create in schema `public`, and its
  `CREATE ROLE` was refused with 42501. No migration ran as `fw_admin`. The
  writer `fw_route_writer` stays on the co-located socket, because no
  writer can cross TCP to Host A;
- R4 negatives:
  - the crossed-role controls cross roles: Host B's enrolled reader
    certificate was presented for another role. On Host A, the WAL
    receiver's own certificate and a SQL-CA certificate with the WAL DN
    were each presented for `fw_guard_reader`. All three were refused with
    one receipt and no statement;
  - the SQL DN from the WAL CA was kept as a CA-separation case and was
    refused;
  - revoking the primary reader's SELECT failed `Fresh` with 42501 and
    opened no session on Host B. The probe had not activated the standby
    reader, so this observation could not have failed (see fix round 2).
    Revoking the standby reader's SELECT
    failed `May_lag` with 42501 and ran no statement on Host A;
- R5 prints only after its assertions;
- R7: Host A logged 6 TCP sessions, all from 172.30.249.11 (2 admitted,
  4 refused). Host B logged 21, all from 172.30.249.12 (17 admitted,
  4 refused). These equal `EXPECTED_RECEIPTS`, and a mismatch fails the run;
- R8: Host B is stopped first, then Host A. The streaming phase took 2.6 s
  (dev) and 2.5 s (release), within the relay's 54 s cap;
- R9: `--check-config` and `--authorized-read-only` are not run (Amendment 8).

Each of the 20 negatives was matched against the facts it observed
(`fixture_evidence.witness`) in `EXPECTED_EVIDENCE`. These facts are
probe outcomes, exit codes and counts of server log lines. In a scratch run
with `--qualify-sql` removed from the fixture flags, the run failed with
`no witness for` its three SQL certificate negatives.

The sentinel held file descriptors 1 and 2, child output and failure text
until it had read 30 secret items into memory. None appeared in either
run's output (8,565 and 8,569 characters). Cleanup removed only each run's
labelled containers, bridge and volumes.

#### Fix round 2: an activated standby, refusal reasons and early secrets

The fix-round-1 re-review found that the revoked-primary-SELECT control could
not detect a fallback to Host B. The probe never activated the standby reader
for `Fresh`, and the reader's pool to Host B exists only after activation.
A scratch run on the fix-round-1 code (old harness and probe), with a probe
mutant whose `Fresh` read also queried the standby after the primary's error
and then reported that error, still passed:
`fresh error database`, `standby_receipts 0`, `standby_statements 0`.

The single `Fresh` and `May_lag` reads now activate the standby reader first.
The probe reports the activation, and the harness reads both logs before it
lets the read run. The control then asserts three things:

- the activation slice of Host B's log holds one admitted session from
  `app` (`standby_activated 1`);
- after the activation, Host B logs no further TCP session
  (`standby_receipts 0`);
- after the activation, Host B logs no statement by `qualification_replica`
  (`standby_statements 0`).

The same mutant, compiled into a scratch copy of the stage, made the new run
fail with `standby_statements 7`, and the outcome was still
`fresh error database`. This shows that, with the reader's pool open, the
router served the refused `Fresh` read on Host A alone. It does not by itself
test a router that opens a new pool of its own to Host B for the refused read.
The Task 5 re-review covered that case with its own live mutant: a second
probe opened its own standby pool and read the key there, and the run failed
with `standby_receipts 1` and `standby_statements 14`.

Changes in what is observed:

- Host A's refused SQL logins are now pinned by the SQLSTATE and message of
  their FATAL line:
  - the two crossed-role certificates pass TLS, because both client CAs are
    trusted, and are refused by PostgreSQL's certificate map:
    `28000 certificate authentication failed for user "fw_guard_reader"`;
  - the CA-separated certificate is refused by the installed guard:
    `28000 FWPQ login profile refused`.
- The sentinel now reads the keys as soon as the fixture has issued them, and
  again before cleanup, whether or not the run failed, besides the three
  points of the run.
- Host B now logs 23 TCP sessions (19 admitted, 4 refused), because each
  single read activates the reader. Host A logs 6 (2 admitted, 4 refused).

On 2026-12-11 `test/pq_containers/build_stage.py` built both stages from
`cf444475`: `fw-pq-stage-cf444475acaf-dev` (sealed tree `ff444a41…4179`) and
`fw-pq-stage-cf444475acaf-release` (`dca1e598…ffed`). Each build logged
`PASS stage-build` with residual `noowners-socket`.

`hosts_postgres02.py --profile dev` and `--profile release` each ran after a
`READY` preflight. The three hosts are containers inside one colima Linux VM,
not independent machines. Both runs ended
`PASS postgres02-container-hosts <profile> 10/10 residual=noowners-socket`.
Their row and negative lines are identical apart from the system identifier,
and all 20 negatives equal `EXPECTED_EVIDENCE`. The streaming phase took
2.4 s (dev) and 2.5 s (release). The sentinel read 30 secret items. None
appeared in either run's output (8,903 and 8,907 characters), and neither
output holds a PEM marker. Cleanup removed only each run's labelled
containers, bridge and volumes. The superseded `fw-pq-stage-b40014361ee9-*`
volumes were then removed by exact name.

### postgres-04 container hosts (Task 6)

`test/pq_containers/hosts_postgres04.py` runs postgres-04 rows P0–P6 on the
postgres-02 hosts plus an adversarial interposer container on the same
internal bridge. All four are containers inside one colima Linux VM, sharing
its kernel, engine and disk; they are not independent machines. The
interposer's root file system is read-only and its only writable storage is a
bounded tmpfs. The disposable RSA and X25519-only material that spec
Amendment 9 allows existed only there and was destroyed with the container.

On 2026-12-17 `test/pq_containers/build_stage.py` built both stages from
`5265edf0`: `fw-pq-stage-5265edf0b94f-dev` (sealed tree `f0986c93…7b79`) and
`fw-pq-stage-5265edf0b94f-release` (`66f55f11…5cec`). Each build logged
`PASS stage-build` with residual `noowners-socket`.

`hosts_postgres04.py --profile dev` and `--profile release` each ran after a
`READY` preflight, with `FRAMEWORK_CONTAINER_HOSTS=required`. Both ended
`PASS postgres04-container-hosts <profile> 7/7 residual=noowners-socket`.
That count is superseded by [fix round 1](#fix-round-1-p1-and-p5-partial-amendment-10)
below: P5's 5 s bound was not exercised and P1 was only partly observed, so
the run now reports `5/7 full partial=P1,P5` and `postgres-04` stays
`partial`.
Their negative and control lines are identical, and every one equals
`EXPECTED_EVIDENCE`:

- P0: the Task 2 TCP guards are present at the stage revision, and
  `lib/db/postgres.ml` and `lib/postgresql_driver/` are unchanged from
  `1489d5c7` to it.
- P1: app → Host B (a `May_lag` read through the router), Host B → Host A
  WAL and Host B → Host A SQL guard read. Each session showed TLSv1.3 and
  `TLS_AES_256_GCM_SHA384` in `pg_stat_ssl`, with the presented certificate's
  serial. Each logged the guard's authorization line in its own session, and
  its leaf and issuer are ML-DSA-65. Each ran its typed query (or
  `IDENTIFY_SYSTEM` and `START_REPLICATION` on the walsender) as the mapped
  `session_user`. The installed guard has no callback counter: the
  authorization line, which the guard logs only after its verify callback
  accepted the chain, stands in for it. On the client side, the helper's
  Certificate, CertificateVerify, Finished and StartupMessage reached an
  interposer that passed every check (TLS 1.3, `TLS_AES_256_GCM_SHA384`,
  MLKEM768, mldsa65, ALPN `postgresql`).
- P2: raw `openssl s_client` logins to Host A from Host B's address, taken
  over by the interposer while Host B was stopped and detached. All 10 cases
  were refused with no guard authorization and no business query. Six failed
  the TLS handshake (`certificate verify failed`). The RSA client leaf (the
  client sends an empty Certificate under Host A's mldsa65-only request) and
  the missing certificate ended in `28000 connection requires a valid client
  certificate`. The unmapped DN and the DN of another role ended in
  `28000 certificate authentication failed for user "fw_guard_reader"`. The
  same client with a valid certificate logged in and ran its pipelined query.
- P3: the helper refused all 17 interposer presentations at 172.30.249.13
  with zero client Certificate and CertificateVerify and no StartupMessage.
  Five ended before ServerHello at the server (`no suitable signature
  algorithm`, `unsupported protocol`, `no suitable key share` twice and
  `no shared cipher`). The stall was closed by the helper after 5.0 s and left
  no helper process or directory.
- P4: crossed bundles were refused during TLS at both hosts, and the impostor
  at Host B's address got no client proof.
- P5 (Amendment 9): a read admitted on generation 1 completed after the
  renewal while new admissions used the renewed certificate. A 30 s read
  admitted on generation 2 ended by the reader's 2 s statement timeout,
  2.0 s after generation 3 was activated, and the retired backend closed.
  The 5 s retirement timer itself is not reached, because no admitted read
  outlives the statement timeout. Revoking through 3 left no backend and no
  helper directory. A restarted reader refused its revoked bundles before
  Host B logged a connection. Host B's CRL refused the revoked leaf during
  TLS and admitted a renewed leaf from the same CA. A lost COMMIT
  acknowledgment on Host A's co-located socket gave `Commit_unknown` after one
  callback and one INSERT. Neither the restarted-reader clause nor the
  lost-COMMIT clause (the two that Amendment 9 restated) crosses the bridge to
  Host A.
- P6: a helper with a wrong digest was refused (exit 7) with no connection
  to Host B; an unmodified copy was admitted. The packer refused RSA server
  CA, client CA, client certificate and client key input and a non-canonical
  address with exit 1, `Generation file refused` and no output. A hand-built
  bundle with a non-canonical address was refused with no connection; the
  same bundle with the canonical address was admitted.

Host A logged 19 TCP sessions (4 admitted, 7 refused in TLS, 8 refused at
login) and Host B 25 (19 admitted, 2 refused in TLS, 5 refused at login).
Every session was accounted for by its own log lines and came from an
expected peer. The sentinel read 98 secret items, including the interposer's
keys. None appeared in either run's output (23,154 and 23,158 characters),
and neither output holds a PEM marker. `hosts_postgres02.py --profile dev`
ran once more against the new dev stage and ended
`PASS postgres02-container-hosts dev 10/10 residual=noowners-socket`.
Cleanup removed only each run's labelled containers, bridge and volumes. The
superseded `fw-pq-stage-cf444475acaf-*` volumes were then removed by exact
name.

#### Fix round 1: P1 and P5 partial (Amendment 10)

The Task 6 review found that P5's 5 s bound was not exercised, that the
renewal check did not show the short read was still in flight at the
takeover, and that P1 lacked two observations its spec row names. The user's
decisions are spec Amendment 10. The hosts are still containers inside one
colima Linux VM, not independent machines, and nothing here is a parity or
readiness claim.

On 2026-12-19 `test/pq_containers/build_stage.py` built both stages from
`6b8d6f1b`: `fw-pq-stage-6b8d6f1be421-dev` (sealed tree `9742e9c7…ac40`) and
`fw-pq-stage-6b8d6f1be421-release` (`8b24685c…ac7f`). Each build logged
`PASS stage-build` with residual `noowners-socket`. After a `READY`
preflight with `FRAMEWORK_CONTAINER_HOSTS=required`, both
`hosts_postgres04.py` runs ended
`PARTIAL postgres04-container-hosts <profile> 5/7 full partial=P1,P5 residual=noowners-socket`.
Their negative and control lines are identical across profiles, and each
equals `EXPECTED_EVIDENCE`.

- P1 is **partly observed** (Amendment 10, U-2). Observed: each of the three
  sessions in `pg_stat_ssl`, with the presented serial, ML-DSA-65 leaf and
  issuer, the mapped `session_user` and its typed query, and exactly one
  guard authorization line in every admitted app → Host B session (one
  session in each run), with the typed query in that session. The earlier
  check needed only one line in total. Not observed on the three real
  sessions: the helper's own post-handshake report (no such channel exists),
  a guard callback-hit counter (none exists), and `MLKEM768` and a fresh
  session. The authorization line, which the guard logs only after its
  verify callback accepted the chain, and the interposer control's
  negotiated parameters stand in for them.
- P2 (Amendment 10, U-3): the RSA client leaf case is kept as it is.
  Under Host A's mldsa65-only CertificateRequest, OpenSSL's client sends an
  empty Certificate, so the refusal shown is the missing-certificate one
  (`28000 connection requires a valid client certificate`). The server's
  handling of an RSA leaf it actually receives is not exercised. The six TLS
  refusals all log `certificate verify failed` on Host A. The alerts the
  client received now separate three of them: the expired leaf
  `certificate_expired`, the untrusted issuer `unknown_ca`, and the wrong
  EKU `unsupported_certificate`. The RSA client CA, the extra RSA
  certificate and the mixed ML-DSA-44 issuer all received
  `handshake_failure`, so those three are not distinguished by cause. Each
  still differs from the passing control.
- P3: the helper speaks direct TLS, so the raw `N` reply is not refused at
  once. Like the stall, it was closed by the helper at its deadline (5.0 s,
  measured at the raw peer), and both left no helper process and no
  `/qa/p3-client` entry. Plaintext PostgreSQL closed at once (0.0 s). The five
  cases that end before ServerHello (RSA leaf, TLS 1.2-only, X25519-only,
  hybrid-only, wrong suite) end at the server's negotiation, so they show
  zero client proof but do not reach the helper's own checks. No case
  exercises a peer that ignores negotiation, such as an unsolicited X25519
  ServerHello.
- P5 is **partial** (Amendment 10, U-1). The probe reported the short read
  admitted on generation 1 as `in-flight` when generation 2's activation
  returned (0.05 s after the read started), Host B still ran it on the
  generation-1 backend right afterwards, and it then completed. New
  admissions used the renewed certificate. A 30 s read admitted on
  generation 2 ended by the reader's 2 s statement timeout, 2.0 s after
  generation 3's activation, and the retired backend closed. The 5 s bound is
  **not exercised**: every v5 reader session has a client deadline of
  `statement_timeout_ms / 1000 + 0.25` s (about 2.25 s), which ends every
  admitted read first, and `Standby_reader.with_reader` takes no timeout. A
  scratch experiment that stopped the serving backend saw the client cut the
  read after 2.24 s while the backend stayed stopped. Follow-up, not
  implemented: a reviewed `lib/` change that lets a qualification reader run
  with a statement timeout above 5 s. No live mutant of the operator (for
  example a `retire` without its grace period) was run, because that too
  needs a `lib/` change. The other P5 clauses are unchanged from round 0.
- P0, P4 and P6 are unchanged from round 0.

Host A logged 19 TCP sessions (4 admitted, 7 refused in TLS, 8 refused at
login) and Host B 25 (19 admitted, 2 refused in TLS, 5 refused at login).
Every session was accounted for by its own log lines and came from an
expected peer. The sentinel read 98 secret items in each run and found none
in the held output (24,695 and 24,699 characters); neither output holds a
PEM marker. `hosts_postgres02.py --profile dev` ran once more against the new
dev stage and ended
`PASS postgres02-container-hosts dev 10/10 residual=noowners-socket`.

RSA scope (review m-6, Amendment 10's note on Amendment 9's wording): besides
the RSA server keys, the interposer generated RSA client keys and an RSA
client CA for the P2 and P6 cases, and Host B's SQL client CA signed, in
memory, a 2-day certificate for an RSA-key sub-CA held only in the
interposer's tmpfs. All of it was destroyed with the container. The sentinel
check read the interposer's private keys, RSA included, into the harness's
memory over `docker exec` standard output, only to scan the held output; they
were never printed, logged or written. Cleanup removed only each run's
labelled containers, bridge and volumes. The superseded
`fw-pq-stage-5265edf0b94f-*` volumes were then removed by exact name.

### Container-hosts alias (Task 7)

`dune build @test/pq_containers/container_hosts --force` now runs
`test/pq_containers/qualify.py`: preflight, the isolation check, P0–P6
(`hosts_postgres04.py`) and R1–R10 (`hosts_postgres02.py`), in that order,
and writes `container-hosts-result.json` in the build directory, checked
against `docs/pq-postgres-container-hosts-result-v1.schema.json`. The hosts
are containers inside one colima Linux VM, not independent machines, and
nothing here is a parity or readiness claim. Spec Amendment 11 records the
user's decisions: a third final line
`PARTIAL container-hosts <full>/<n> partial=<rows>` that exits 1 under
`FRAMEWORK_CONTAINER_HOSTS=required`, and "no engine reachable" exercised
only through a context name that does not exist. Colima itself was not
stopped, restarted or reconfigured for any of these runs.

On 2026-12-19 `test/pq_containers/build_stage.py` built both stages from
`d4cd8bbd`: `fw-pq-stage-d4cd8bbdb9e4-dev` (sealed tree `1f251e8f…401b`) and
`fw-pq-stage-d4cd8bbdb9e4-release` (`7facdfee…a3d7`), each `PASS stage-build`
with residual `noowners-socket`. With `FRAMEWORK_CONTAINER_HOSTS=required`
and `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, the alias ran in each profile
against context `colima`:

```text
READY residual=noowners-socket
PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket
PARTIAL postgres04-container-hosts <profile> 5/7 full partial=P1,P5 residual=noowners-socket
PASS postgres02-container-hosts <profile> 10/10 residual=noowners-socket
PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket
```

Both runs exited 1, as a PARTIAL run must in required mode, so neither is a
PASS and neither may be cited as one. The result files name revision
`d4cd8bbd`, the build image, the isolation image, the native and stage
digests, each step, and P1 and P5 as partial with their Amendment 10
reasons; every other row passed. The negative and control lines of the two
runs are identical. Host A logged 19 TCP sessions in the postgres-04 step
(4 admitted, 7 refused in TLS, 8 at login) and Host B 25 (19, 2, 5); the
postgres-02 step logged 6 on Host A and 23 on Host B, each equal to the
expected counts. The sentinel read 98 secret items in the postgres-04 step
and 30 in the postgres-02 step and found none in the held output, and
neither log holds a PEM marker.

The Task 6 re-review minors are closed in this run: P2 now asserts the
alerts (`certificate_expired`, `unknown_ca`, `unsupported_certificate`, and
`handshake_failure` for the three causes that stay indistinguishable); the
Host B check after the P5 takeover is one query on a `psql` session opened
before it (0.001 s in both runs, with the generation-1 short read still
active); a serving peer that does not stop is also halted inside the
interposer; and `hosts_postgres04.py`'s own PARTIAL line exits 1 in required
mode.

With `FRAMEWORK_CONTAINER_CONTEXT` naming a context that does not exist, the
alias ended `SKIPPED container-hosts: context_absent` in both profiles, exit 0
by default and 1 with `FRAMEWORK_CONTAINER_HOSTS=required`, and no step after
preflight ran. The full gate was run from a fresh clone the same way; that
is how its "no container engine reachable" condition is shown here.
Cleanup removed only each run's labelled containers, bridge and volumes. The
superseded `fw-pq-stage-6b8d6f1be421-*` volumes were then removed by exact
name.

#### Fix round 1: non-git runtest, result file and step bounds

The Task 7 review fixes changed bound files, so both stages were rebuilt on
2026-12-20 from `9786c9fd`: `fw-pq-stage-9786c9fda125-dev` (sealed tree
`3bc7c557…0854`) and `fw-pq-stage-9786c9fda125-release` (`5019b74a…7d19`),
each `PASS stage-build` with residual `noowners-socket`, and preflight on the
native volume and both stages was `READY residual=noowners-socket`. Spec
Amendment 11a records the user's confirmations: the PARTIAL line keeps the
` residual=<names>` suffix, and a PARTIAL run exits 0 by default and 1 with
`FRAMEWORK_CONTAINER_HOSTS=required`. With that variable and
`FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, the alias ran against context
`colima` in each profile (about 300 s each):

```text
READY residual=noowners-socket
PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket
PARTIAL postgres04-container-hosts <profile> 5/7 full partial=P1,P5 residual=noowners-socket
PASS postgres02-container-hosts <profile> 10/10 residual=noowners-socket
PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket
```

Both runs exited 1, so neither is a PASS and neither may be cited as one.
The result files are schema-valid, name revision `9786c9fd` and the new
stage digests, and record P1 and P5 as partial with their Amendment 10
reasons; every other row passed. Receipts, P2 alerts, the P5 takeover
snapshot (0.001 s, short read still active) and the sentinel counts (98 and
30 items, none visible) are the same as in the run above. With
`FRAMEWORK_CONTAINER_CONTEXT` naming a context that does not exist, the
alias again ended `SKIPPED container-hosts: context_absent` in both
profiles, exit 0 by default and 1 when required. Colima was not stopped,
restarted or reconfigured. The hosts are containers inside one VM, not
independent machines.

The alias's offline checks now run against a throwaway git checkout, so
`runtest` passes on a `git archive` copy as well as a clone; the alias
itself still requires the source root to be a git top level. A dune profile
other than dev or release ends `profile_unknown` even with
`FW_QUALIFY_PROFILE` set outside dune; each step has a generous wall-clock
bound (interrupt, then kill: `<step>_timeout`); an earlier result file is
removed before a run, an unexpected error ends `FAILED container-hosts:
internal_error`, and the result is renamed into place. The superseded
`fw-pq-stage-d4cd8bbdb9e4-*` volumes were then removed by exact name.

#### outbound-01 Task 1 ALPN rerun

outbound-01 Task 1 (`d5a77f09`) made the ALPN that `cert_policy.h` requires
a parameter. The four PostgreSQL callers (`profile.c`, `mutual.c` and both
`server_guard.c` copies) now pass `FW_ALPN_POSTGRESQL` (`"postgresql"`), so
the checks they make are meant to be unchanged. Spec Amendment 1 of the
outbound-01 design (user decision U4) asked for this container rerun as the
live regression check. Both stages were rebuilt on 2026-12-20 from
`d5a77f09`: `fw-pq-stage-d5a77f09fae6-dev` (sealed tree `03bf23ea…a611`) and
`fw-pq-stage-d5a77f09fae6-release` (`2fc5fe7a…8672`), each `PASS stage-build`
with residual `noowners-socket`. Preflight on the native volume and both
stages, run from a fresh local clone of `d5a77f09`, was
`READY residual=noowners-socket`. With `FRAMEWORK_CONTAINER_HOSTS=required`
and `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, the alias ran against context
`colima` in each profile:

```text
READY residual=noowners-socket
PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket
PARTIAL postgres04-container-hosts <profile> 5/7 full partial=P1,P5 residual=noowners-socket
PASS postgres02-container-hosts <profile> 10/10 residual=noowners-socket
PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket
```

Both runs exited 1, so neither is a PASS and neither may be cited as one.
The row results are the same as in fix round 1: P1 and P5 partial with
their Amendment 10 reasons, and every other row passed. The result files
name revision `d5a77f09`. This rerun only shows that the ALPN change did not
alter these results. It adds no new coverage, and nothing here is a parity
or readiness claim. The hosts are containers inside one colima Linux VM, not
independent machines. Colima was not stopped, restarted or reconfigured. The
superseded `fw-pq-stage-9786c9fda125-*` volumes were then removed by exact
name.

### Earlier Docker Desktop build

The command below is the earlier Docker Desktop form. It bind-mounts host
paths, which colima cannot do for a checkout under `/Volumes`, so the colima
build above replaces it.

Create a new private directory for output. Mount the full native output at
`/opt/framework-pq` in subsequent disposable containers, read-only. Set the
variables below to absolute paths. The build stage is executable so PostgreSQL
can run its compile probes. It has a 1,200 MiB tmpfs and two build jobs.

```sh
docker --context desktop-linux run --rm --pull=never --network none \
  --memory 3g --pids-limit 256 --cpus 2 --security-opt no-new-privileges \
  --tmpfs /build:rw,exec,size=1200m \
  --mount "type=bind,src=$DEBIAN_PACKAGES,dst=/inputs/debian,readonly" \
  --mount "type=bind,src=$PG19_ARCHIVE,dst=/inputs/postgresql-19.0.tar.bz2,readonly" \
  --mount "type=bind,src=$OPENSSL_ARCHIVE,dst=/inputs/openssl-3.5.10.tar.gz,readonly" \
  --mount "type=bind,src=$PWD/test/pq_postgres/build_private_linux_native.sh,dst=/inputs/build.sh,readonly" \
  --mount "type=bind,src=$NATIVE_OUTPUT,dst=/opt/framework-pq" \
  --entrypoint /bin/sh sha256:12c8070375a61a50d98d7c736cec95d572f0518693495423ea8629429255e8db \
  /inputs/build.sh
```

Use the complete output only after the command exits successfully and writes
`build-complete`. PostgreSQL is installed under `postgres`. Its dynamic
loader must resolve OpenSSL to `openssl-server/lib`. Stock PostgreSQL 19
requires the compatible server-side OpenSSL interface mentioned in the native
qualification. The separately built `openssl-client` keeps the framework's
strict `no-deprecated`, `no-engine` and `no-legacy` configuration. The
builder records executable and library hashes plus PostgreSQL runtime linkage.

The Linux arm64 build completed with PostgreSQL 19.0. Its runtime loader
resolved both `libssl.so.3` and `libcrypto.so.3` under
`/opt/framework-pq/openssl-server/lib`. The build filesystem held 233 MiB
after dropping the two OpenSSL build trees. The three final prefixes
occupied 84 MiB on the host.

For the live follow-up, stage `framework-core`, `framework-db`,
`framework-db-pq`, `framework-db-pq-wal` and `framework-db-pq-server`
from the exact reviewed application revision using a Linux OCaml switch.
The local staging check used OCaml 5.5.2, Dune 3.25.0 and the reviewed
`postgresql` 5.4.0+framework1 overlay, built offline against the cached
non-SSL libpq. The switch came from the previous task-owned Linux build
and retained its original absolute path and versioned bytecode interpreter
links. The stage used a disposable writable source snapshot with a
relative Dune build directory. It compiled the native receiver probe
against the installed `framework-db-pq-wal.startup` package.
Stage only the resulting Linux packages and the above native prefixes into
fresh containers. Generate separate synthetic server and receiver credentials,
provision the explicit private pair and run the positive and refusal tests
over the bridge. Confirm server-observed peer identity, TLS profile, replay,
revocation and teardown. Separate-host deployment evidence requires further
qualification.
