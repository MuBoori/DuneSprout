"""Build the Linux OCaml 5.5.2 stage and a non-SSL libpq offline in an engine volume.

Explicitly invoked, never part of an alias. For one committed revision and one
profile (dev or release) it copies, by `docker cp` into a created offline
container: the opam 2.6.1 linux-arm64 binary, the OCaml 5.5.2 and uring 2.15.1
sources (placed in the opam download cache under their pinned SHA-256), the
local opam-repository snapshot and download cache (each checked against its
artifacts.json pin first), and a sha256sum manifest of all of it. `git archive
<revision>` is never copied in: it is streamed into the build script's standard
input (fix round 7), hashed on the stream and extracted without the record
files, so no archive file and no record file ever exists in the container; the
extracted tree must then be exactly the archive minus the record members (fix
round 8, extracted_tree_digest). The
driver itself must be the revision's own build_stage.py. The
container runs with `--network none`, `--pull=never`, `--memory 3g`, `--cpus 2`,
`no-new-privileges` and `--cap-drop ALL` with no capability added back
(`TAR_OPTIONS=--no-same-owner` replaces CHOWN). The authorized inputs volume
(PostgreSQL 15.20 source) and the sealed native volume (the static strict OpenSSL
client prefix) are mounted read-only. The output is a new
`fw-pq-stage-<revision[:12]>-<profile>` volume labelled `artifact=stage`.

Inside, the script (BUILD_SCRIPT) checks its mounts, its network and every
input, extracts the streamed archive with the record files
(stage_manifest.EXCLUDED) left out, checks the stream's SHA-256 and the records'
absence before any build step, and scans the container for a copy of the
archive or a record file then, before dune runs and after the last build step
(RECORD_CHECKS, fix rounds 6 and 7, spec Amendment 7), builds libpq 15.20 with
`--without-openssl` and makes pkg-config name only it, with
`-Wl,-rpath,/opt/framework-stage/libpq/lib`, so the postgresql binding and every
executable linking it load the stage libpq by RUNPATH rather than the image's
Debian libpq5. It creates an opam switch with `ocaml-base-compiler.5.5.2`, the
`config/opam-repository` overlay and the exported package set, installs
framework-core, framework-db, framework-db-pq, framework-db-pq-wal and
framework-db-pq-server in the requested profile, plants warning 8 and 74
violations that must fail, builds the bridge, router, generation and driver
probes, runs check_router_types.py, check_operator_install.py and
check_driver_install.py, checks every probe's and tool's linkage with no
LD_LIBRARY_PATH (the named ones, then every dynamic ELF object of the stage),
and writes `stage-manifest.json` with the revision, the source digest of the
whole revision tree minus stage_manifest.EXCLUDED and that exclusion list. The
streamed archive must be exactly the revision's tree (check_archive). After the
read-only VERIFY the driver seals the volume (see engine.seal_script) and
records it.

Usage:
  python3 -B -I build_stage.py build REVISION PROFILE --toolchain DIR [--toolchain DIR ...]
      --key opam-dev-pubkey.pgp --signature opam-2.6.1-arm64-linux.sig --log PATH [--record]
  python3 -B -I build_stage.py verify-signature --toolchain DIR [...] --key PATH --signature PATH
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import engine as engine_module  # noqa: E402
import inputs as inputs_module  # noqa: E402
import stage_manifest  # noqa: E402

ARTIFACTS = HERE / "artifacts.json"
STAGE = stage_manifest.STAGE
INPUT_DIR = "/stage-inputs"
PROFILES = stage_manifest.PROFILES
SCRIPT_NAME = "build.sh"
INPUTS_MANIFEST = "stage-inputs.sha256"
BUILD_TIMEOUT = 4 * 60 * 60
# Spec Amendments 1 and 5. uring is required on Linux by eio_linux through eio_main.
TOOLCHAIN = {
    "opam-2.6.1-arm64-linux": {
        "sha256": "8b24ef2f3f44a31763f54878454fb52afa1f2db7e00abed58b8d4e7ee7e290a6",
        "sha512": "078003be1917ba57f740a2520fe2404128c0e02a94fb760e52433418f5f2a5bf8a255ae0ba7fd78b46ed56820b6ce23c8349a5970d8e8d1b2196af94e7a04b05"},
    "ocaml-5.5.2.tar.gz": {
        "sha256": "bb3ffef5e4fce4f04915b9f254f570663311e1f227fd669aa87a5ef7de9a1523"},
    "uring-2.15.1.tbz": {
        "sha256": "8fb8af40f2836ce22a8f27249d0b1223e7908eb02fdd4ebab569842144ddc0b1",
        "sha512": "077b848b83960326f7a0e5dff74a092c3ad2ddfe890036859260eb96640f2b85f57801c9d8d62a14a22fad87c3105a3c8bef36a42fe4e7374093c569f1b82321"},
}
CACHED_SOURCES = ("ocaml-5.5.2.tar.gz", "uring-2.15.1.tbz")
# The opam release key named by ocaml/opam release/sign.sh (OPAM_DEV_KEY) and by
# ocaml/setup-ocaml, published at https://opam.ocaml.org/opam-dev-pubkey.pgp.
OPAM_KEY_FINGERPRINT = "92C526AE50DF39470EB2911BED4CF1CA67CBAA92"
OPAM_KEY_SHA256 = "d6f2efcb9d76fb490db8dd955f5f87d18907cf1b5c286c6c47cb1c1363bf5cb7"
OPAM_SIGNATURE = ("opam-2.6.1-arm64-linux.sig", "8a39418ea18e9dd54729276ad9540c65e9cb21df4594c1f55cfffd449fa604ea")
COMPILER = "ocaml-base-compiler.5.5.2"
_REVISION = re.compile(r"[0-9a-f]{40}")
_CHUNK = 1 << 20

# Fix round 1, I1: every probe and tool must load the stage's non-SSL libpq by its
# RUNPATH, with no LD_LIBRARY_PATH, and no libssl, libcrypto, libk5crypto or
# libgssapi. `linkage FILE [libpq]` checks one file; with `libpq` it must load it.
LINKAGE = r"""linkage() {
  out=$(env -u LD_LIBRARY_PATH ldd "$1" 2>&1) || fail "ldd $1 failed"
  if printf '%s\n' "$out" | grep -Eq 'libssl|libcrypto|libk5crypto|libgssapi'; then
    fail "$1 loads an SSL or GSSAPI library"
  fi
  if printf '%s\n' "$out" | grep 'libpq' | grep -Fqv "=> $STAGE/libpq/lib/libpq.so"; then
    fail "$1 resolves libpq outside $STAGE/libpq/lib"
  fi
  if [ "${2:-}" = libpq ] && ! printf '%s\n' "$out" | grep -Fq "libpq.so.5 => $STAGE/libpq/lib/libpq.so.5"; then
    fail "$1 does not load the stage libpq"
  fi
}
# Every file that must load the stage libpq, then the tools that must not load SSL.
LIBPQ_USERS="prefix/libexec/private-relay-bridge-probe prefix/libexec/private-sql-bridge-probe
  prefix/libexec/private-standby-reader-probe prefix/libexec/private-standby-fence-probe
  prefix/libexec/private-tenant-standby-probe prefix/libexec/private-router-bridge-probe
  prefix/libexec/operator-router-probe prefix/libexec/driver-probe prefix/libexec/generation-probe
  prefix/bin/framework-pq-deployment-probe prefix/bin/framework-pq-wal-receiver
  opam-root/fw/lib/stublibs/dllpostgresql_stubs.so"
NO_SSL="prefix/bin/framework-pq-pack-generation prefix/lib/framework-db-pq/framework-pq-transport-helper
  prefix/lib/framework-db-pq-wal/framework-pq-physical-relay libpq/lib/libpq.so"
# Fix round 2, M-2: every dynamic ELF object under the stage, named above or not
# (stub libraries, plugins, the switch's tools), gets the same linkage check.
# ELF_LIST prints each regular file that is an ELF executable or shared object
# with a PT_DYNAMIC program header; a static executable cannot load a library
# by ldd's rules and is skipped. An unknown ELF class or byte order, a truncated
# header or a file name holding a newline fails the sweep. Fix round 3, M-d: a
# link (to a file or a directory) whose resolved target leaves the stage fails
# the sweep; a link inside the stage is skipped, since its target is swept as
# the regular file it resolves to.
ELF_LIST='import os, struct, sys
stage = os.path.realpath(sys.argv[1])
def inside(path):
    target = os.path.realpath(path)
    if target != stage and not target.startswith(stage + "/"):
        sys.exit("a link leaves the stage: " + path)
for directory, dirs, files in os.walk(sys.argv[1]):
    dirs.sort()
    for name in dirs:
        if os.path.islink(os.path.join(directory, name)):
            inside(os.path.join(directory, name))
    for name in sorted(files):
        path = os.path.join(directory, name)
        if os.path.islink(path):
            inside(path)
            continue
        if not os.path.isfile(path):
            continue
        with open(path, "rb") as handle:
            head = handle.read(64)
            if head[:4] != b"\x7fELF":
                continue
            if "\n" in path:
                sys.exit("a file name holds a newline: %r" % path)
            if len(head) < 52 or head[4] not in (1, 2) or head[5] not in (1, 2):
                sys.exit("unknown ELF class or byte order: " + path)
            order, wide = "<" if head[5] == 1 else ">", head[4] == 2
            if struct.unpack_from(order + "H", head, 16)[0] not in (2, 3):
                continue
            offset = struct.unpack_from(order + ("Q" if wide else "I"), head, 32 if wide else 28)[0]
            size, count = struct.unpack_from(order + "HH", head, 54 if wide else 42)
            dynamic = False
            for index in range(count):
                handle.seek(offset + index * size)
                entry = handle.read(4)
                if len(entry) < 4:
                    sys.exit("truncated ELF program header: " + path)
                dynamic = dynamic or struct.unpack(order + "I", entry)[0] == 2
            if dynamic:
                print(path)'
elf_sweep() {
  elves=$(python3 -I -B -c "$ELF_LIST" "$STAGE") || fail "the ELF sweep failed"
  set -- $LIBPQ_USERS $NO_SSL
  minimum=$# n=0
  set -f
  saved_ifs=$IFS
  IFS='
'
  for f in $elves; do linkage "$f"; n=$((n + 1)); done
  IFS=$saved_ifs
  set +f
  test "$n" -ge "$minimum" || fail "the ELF sweep found $n dynamic ELF objects, fewer than the $minimum named ones"
  echo "check $n dynamic ELF objects load no SSL or GSSAPI library and no libpq outside $STAGE/libpq/lib"
}
"""

# Fix rounds 6 and 7 (spec Amendment 7): no record file (stage_manifest.EXCLUDED)
# and no copy of the source archive is readable anywhere in the build container
# once any build step runs. The archive is never a file in the container: the
# driver streams it into the build script's standard input, and extract_source
# tees the stream into sha256sum (through a FIFO, which holds no data) and into
# GNU tar, which leaves the two record members out (--exclude, anchored, no
# wildcards). The stream's SHA-256 must equal the archive digest the host
# checked (check_archive) before any build step; standard input is then
# /dev/null. Fix round 8: the extracted tree is then listed (TREE_LIST) and must
# equal extracted_tree_digest(archive), computed on the host from the archive
# minus the record members, so a tar that writes part of the tree, or more, and
# exits 0 fails the build. records_absent fails while either record path exists, as a file,
# a directory or a (dangling) link, or while a record directory is a link or
# not a directory. no_record_copies fails while /stage-inputs/source.tar exists,
# while any regular file outside /proc and /sys (the extracted tree, the build
# tree and, since fix round 8, /dev included) has the archive's or a record file's SHA-256, so a
# bound file equal to a record file is refused too, while /stage-inputs holds an
# uncompressed tar, or while any uncompressed tar elsewhere holds a record
# member or cannot be read. build_container (MOUNT_CHECK, fix round 8) fails on a
# mount that is not, by path and filesystem type, one of the engine's own mounts
# seen in the build container (overlay root; proc /proc and its read-only proc
# submounts; the tmpfs masks of /proc and /sys files and directories; tmpfs
# /dev, devpts /dev/pts, mqueue /dev/mqueue, tmpfs /dev/shm; sysfs /sys and
# cgroup2 /sys/fs/cgroup), the three volumes (read-only inputs and native,
# writable stage) or the engine's /etc/{hosts,hostname,resolv.conf} files, the
# volumes and files from one device under the engine's volumes/ and containers/
# directories and not on a host share; it also fails on a network interface
# other than lo. records_absent and extract_source take the tree as $1,
# extract_source the archive digest and tree digest as $2 and $3,
# no_record_copies the root to scan ("/" in the build) and build_container the
# mount table and the interface directory; all need `fail`.
RECORD_CHECKS = (
    "RECORDS=\"" + " ".join(stage_manifest.EXCLUDED) + "\"\n"
    "RECORD_PARENTS=\"" + " ".join(sorted({"/".join(r.split("/")[:i]) for r in stage_manifest.EXCLUDED
                                             for i in range(1, r.count("/") + 1)})) + "\"\n"
    "RECORD_EXCLUDES=\"" + " ".join("--exclude=" + r for r in stage_manifest.EXCLUDED) + "\"\n"
    + r"""record_parents() {
  for d in $RECORD_PARENTS; do
    if test -L "$1/$d" || { test -e "$1/$d" && ! test -d "$1/$d"; }; then
      fail "the record directory $d is a link or not a directory"
    fi
  done
}
records_absent() {
  record_parents "$1"
  for r in $RECORDS; do
    if test -e "$1/$r" || test -L "$1/$r"; then fail "the record file $r is present in the build tree"; fi
  done
}
extract_source() {
  fifo="$TMPDIR/source.fifo"
  mkfifo -m 0600 "$fifo"
  sha256sum < "$fifo" > "$TMPDIR/source.sha256" &
  hasher=$!
  tee "$fifo" | { tar -xf - -C "$1" --anchored --no-wildcards $RECORD_EXCLUDES; cat > /dev/null; }
  wait "$hasher" || fail "the streamed source archive could not be hashed"
  rm -f "$fifo"
  exec < /dev/null
  streamed=$(cut -d' ' -f1 "$TMPDIR/source.sha256")
  rm -f "$TMPDIR/source.sha256"
  test "$streamed" = "$2" || fail "the streamed source archive is not the pinned git archive ($streamed)"
  records_absent "$1"
  listed=$(python3 -I -B -c "$TREE_LIST" "$1") || fail "the extracted tree could not be listed"
  test -n "$3" && test "$listed" = "$3" \
    || fail "the extracted tree is not the archive without the record files ($listed)"
}
TREE_LIST='import hashlib, os, stat, sys
top = os.fsencode(sys.argv[1])
entries = []
for directory, dirs, files in os.walk(top):
    for name in dirs + files:
        path = os.path.join(directory, name)
        rel, mode = os.path.relpath(path, top), os.lstat(path).st_mode
        if stat.S_ISLNK(mode):
            entries.append((rel, b"l", os.readlink(path)))
        elif stat.S_ISDIR(mode):
            entries.append((rel, b"d", b""))
        elif stat.S_ISREG(mode):
            digest = hashlib.sha256()
            with open(path, "rb") as handle:
                for block in iter(lambda: handle.read(1 << 20), b""):
                    digest.update(block)
            entries.append((rel, b"x" if mode & 0o100 else b"f", digest.hexdigest().encode()))
        else:
            entries.append((rel, b"?", b""))
listing = b"framework-stage-tree 1\n" + b"".join(b"\0".join(e) + b"\0" for e in sorted(entries))
print(hashlib.sha256(listing).hexdigest())'
NO_COPIES='import hashlib, os, stat, sys, tarfile
top, records, wanted = sys.argv[1], sys.argv[2].split(), set(sys.argv[3:])
inputs = os.path.join(top, "stage-inputs") + "/"
found, files, unread = [], 0, 0
def holds_record(path):
    try:
        with tarfile.open(path, "r:") as archive:
            names = [member.name for member in archive]
    except Exception:
        return True
    return any(n.lstrip("./") == r or n.endswith("/" + r) for n in names for r in records)
for directory, dirs, names in os.walk(top):
    dirs[:] = sorted(d for d in dirs if directory != top or d not in ("proc", "sys"))
    for name in sorted(names):
        path = os.path.join(directory, name)
        try:
            if not stat.S_ISREG(os.lstat(path).st_mode):
                continue
            with open(path, "rb") as handle:
                head = handle.read(512)
                digest = hashlib.sha256(head)
                for block in iter(lambda: handle.read(1 << 20), b""):
                    digest.update(block)
        except OSError:
            unread += 1
            continue
        files += 1
        if digest.hexdigest() in wanted:
            found.append(path + " is a copy of the source archive or a record file")
        elif head[257:262] == b"ustar":
            if path.startswith(inputs):
                found.append(path + " is an uncompressed tar in /stage-inputs")
            elif holds_record(path):
                found.append(path + " is a tar that holds a record file or cannot be read")
if found:
    sys.exit("\n".join(found[:20]))
print("%d %d" % (files, unread))'
no_record_copies() {
  if test -e "${1%/}/stage-inputs/source.tar" || test -L "${1%/}/stage-inputs/source.tar"; then
    fail "the source archive is present in the build container"
  fi
  counts=$(python3 -I -B -c "$NO_COPIES" "$1" "$RECORDS" $COPY_DIGESTS) \
    || fail "a copy of the source archive or a record file is readable in the build container"
  set -- $counts
  echo "check no copy of the source archive or a record file in $1 files of the build container ($2 unreadable)"
}
MOUNT_CHECK='import re, sys
ENGINE = {"/": ("overlay", "overlay"), "/proc": ("proc", "proc"), "/dev": ("tmpfs", "tmpfs"),
          "/dev/pts": ("devpts", "devpts"), "/dev/mqueue": ("mqueue", "mqueue"), "/dev/shm": ("tmpfs", "shm"),
          "/sys": ("sysfs", "sysfs"), "/sys/fs/cgroup": ("cgroup2", "cgroup")}
PROC_READ_ONLY = ("/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys", "/proc/sysrq-trigger")
MASKED_DIRECTORIES = ("/proc/acpi", "/proc/asound", "/proc/scsi", "/sys/firmware", "/sys/devices/virtual/powercap")
MASKED_FILES = ("/proc/interrupts", "/proc/kcore", "/proc/keys", "/proc/latency_stats", "/proc/sched_debug",
                "/proc/timer_list", "/proc/timer_stats")
VOLUMES = {"/inputs": True, "/opt/framework-pq": True, "/opt/framework-stage": False}
ENGINE_FILES = ("/etc/hosts", "/etc/hostname", "/etc/resolv.conf")
SHARES = ("virtiofs", "9p", "nfs", "nfs4", "cifs", "smb3", "smbfs", "sshfs", "fuse")
mounts, problems = {}, []
for line in open(sys.argv[1], encoding="utf-8", errors="surrogateescape").read().splitlines():
    fields = line.split(" ")
    if "-" not in fields[6:] or len(fields) < fields.index("-", 6) + 3:
        problems.append("an unreadable mount table line: " + line)
        continue
    separator = fields.index("-", 6)
    point = fields[4]
    if point in mounts:
        problems.append(point + " is mounted twice")
    mounts[point] = {"device": fields[2], "root": fields[3], "ro": "ro" in fields[5].split(","),
                     "type": fields[separator + 1], "source": fields[separator + 2]}
def device(point):
    return mounts.get(point, {}).get("device")
for point in ("/", "/proc", "/dev", "/sys", *VOLUMES):
    if point not in mounts:
        problems.append("the build container has no mount at " + point)
for point, m in sorted(mounts.items()):
    share = m["type"] in SHARES or m["type"].startswith("fuse")
    if point in ENGINE:
        ok = (m["type"], m["source"]) == ENGINE[point] and m["root"] == "/"
    elif point in PROC_READ_ONLY:
        ok = m["type"] == "proc" and m["ro"] and m["device"] == device("/proc") and m["root"] == point[len("/proc"):]
    elif point in MASKED_DIRECTORIES:
        ok = m["type"] == "tmpfs" and m["ro"] and m["root"] == "/"
    elif point in MASKED_FILES:
        ok = m["type"] == "tmpfs" and m["device"] == device("/dev") and m["root"] == "/null"
    elif point in VOLUMES:
        ok = (not share and m["ro"] == VOLUMES[point] and m["device"] == device("/opt/framework-stage")
              and re.fullmatch(r"/(.+/)?volumes/[^/]+/_data", m["root"]) is not None)
    elif point in ENGINE_FILES:
        ok = (not share and m["device"] == device("/opt/framework-stage")
              and re.fullmatch(r"/(.+/)?containers/[0-9a-f]+/" + re.escape(point[len("/etc/"):]), m["root"]) is not None)
    else:
        ok = False
    if not ok:
        problems.append("the build container has an unexpected mount at %s (%s %s from %s)"
                        % (point, m["type"], "ro" if m["ro"] else "rw", m["root"]))
if problems:
    sys.exit("\n".join(problems))
print(len(mounts))'
build_container() {
  counted=$(python3 -I -B -c "$MOUNT_CHECK" "$1") || fail "the build container mounts more than the engine and the stage volumes"
  test "$(ls "$2")" = lo || fail "the build container has a network interface other than lo"
  echo "check the build container's $counted mounts are the engine's own (by path and type), the read-only inputs and native volumes and the stage volume, and it has no network"
}
""")

BUILD_SCRIPT = r"""set -eu
umask 022
profile=$1
revision=$2
archive=$3
source_digest=$4
record_digests=${5:-}
tree_digest=$6
COPY_DIGESTS="$archive $record_digests"
S=/opt/framework-stage
STAGE=$S
I=/stage-inputs
fail() { echo "stage: $*" >&2; exit 1; }
""" + LINKAGE + RECORD_CHECKS + r"""
sha() { sha256sum < "$1" | cut -d' ' -f1; }
test "$(uname -m)" = aarch64 || fail "not aarch64"
case "$profile" in dev|release) ;; *) fail "unknown profile" ;; esac
test -z "$(ls -A "$S")" || fail "the stage volume is not empty"
build_container /proc/self/mountinfo /sys/class/net
cd "$I"
sha256sum -c --quiet stage-inputs.sha256 || fail "stage inputs do not match their manifest"
cd /inputs
grep -F '  postgresql-15.20.tar.bz2' inputs.sha256 | sha256sum -c --quiet || fail "postgresql-15.20 source"
test -f /opt/framework-pq/framework-verified || fail "the native volume is not sealed"
ossl=/opt/framework-pq/openssl-client
test -f "$ossl/lib/libssl.a" && test -f "$ossl/lib/libcrypto.a" || fail "no static strict OpenSSL archives"
echo "check inputs and the sealed native volume"

export HOME="$S/home" TMPDIR="$S/tmp" OPAMROOT="$S/opam-root" OPAMYES=1 OPAMROOTISOK=1 OPAMNODEPEXTS=1
export OPAMCOLOR=never OPAMJOBS=2 OPAMDOWNLOADJOBS=1 OPAMNOENVNOTICE=1 TAR_OPTIONS=--no-same-owner LC_ALL=C.UTF-8
mkdir -p "$HOME" "$TMPDIR" "$S/bin" "$S/src"
install -m 0555 "$I/opam" "$S/bin/opam"
export PATH="$S/libpq/bin:$S/bin:$PATH"
unset LD_LIBRARY_PATH PKG_CONFIG_PATH
extract_source "$S/src" "$archive" "$tree_digest"
echo "check the streamed source archive $archive, extracted without the record files $RECORDS as the tree $tree_digest"
no_record_copies /

echo "== libpq 15.20 without SSL"
mkdir "$TMPDIR/pg"
tar -xjf /inputs/postgresql-15.20.tar.bz2 -C "$TMPDIR/pg"
cd "$TMPDIR/pg/postgresql-15.20"
./configure --prefix="$S/libpq" --without-openssl --without-icu --without-readline --without-zlib \
  --without-gssapi --without-ldap > "$TMPDIR/pg-configure.log"
make -j2 -C src/include install > /dev/null
make -j2 -C src/interfaces/libpq install > /dev/null
make -j2 -C src/bin/pg_config install > /dev/null
if grep -q '^#define USE_OPENSSL 1' "$S/libpq/include/pg_config.h"; then fail "libpq was configured with OpenSSL"; fi
if ldd "$S/libpq/lib/libpq.so" | grep -q 'libssl\|libcrypto'; then fail "libpq links OpenSSL"; fi
test "$(pg_config --version)" = "PostgreSQL 15.20" || fail "pg_config is not 15.20"
# The binding's discover step asks pkg-config first; the image's libpq-dev
# (Debian libpq5 with OpenSSL and GSSAPI) must stay invisible, and the stage
# libpq carries its own RUNPATH into every binding user.
pc="$S/libpq/lib/pkgconfig/libpq.pc"
sed -i 's|^Libs: \(.*\)$|Libs: \1 -Wl,-rpath,${libdir}|' "$pc"
export PKG_CONFIG_LIBDIR="$S/libpq/lib/pkgconfig"
libs=" $(pkg-config --libs libpq) "
case "$libs" in *" -L$S/libpq/lib "*" -Wl,-rpath,$S/libpq/lib "*) ;;
  *) fail "pkg-config does not name the stage libpq with its RUNPATH:$libs" ;; esac
linkage "$S/libpq/lib/libpq.so"
echo "check libpq 15.20 has no SSL and links no OpenSSL, and pkg-config names it with -Wl,-rpath"

echo "== opam switch (offline)"
mkdir "$TMPDIR/repo"
tar -xzf "$I/repo/default.tar.gz" -C "$TMPDIR/repo"
opam init --bare --no-setup --disable-sandboxing default "$TMPDIR/repo"
cp -R "$I/download-cache" "$OPAMROOT/download-cache"
opam switch create fw --empty
opam repository add framework-local "$S/src/config/opam-repository" --this-switch --rank=1 --switch fw
opam install --switch fw ocaml-base-compiler.5.5.2 $(cat "$I/packages")
eval "$(opam env --switch fw --set-switch)"
test "$(ocamlc -version)" = 5.5.2 || fail "OCaml is not 5.5.2"
test "$(opam list --switch fw --installed --short --columns=version postgresql)" = "5.4.0+framework1" \
  || fail "postgresql.5.4.0+framework1 is not installed"
opam list --switch fw --installed --columns=name,version > "$S/stage-switch.txt"
linkage "$OPAM_SWITCH_PREFIX/lib/stublibs/dllpostgresql_stubs.so" libpq
echo "check OCaml $(ocamlc -version), dune $(dune --version), postgresql 5.4.0+framework1"

echo "== framework ($profile)"
cd "$S/src"
records_absent "$S/src"
no_record_copies /
export FRAMEWORK_OPENSSL_PREFIX="$ossl"
unset OCAMLPATH DUNE_BUILD_DIR
b="--root . --build-dir _stage --profile $profile"
dune printenv $b . | tr -s ' \n' '  ' | grep -q -- '-w +8+74 -warn-error +8+74' \
  || fail "warnings 8 and 74 are not fatal in the $profile profile"
mkdir test/stage_warnings
printf '(executables (names partial degraded))\n' > test/stage_warnings/dune
printf 'let f = function Some x -> x\nlet () = print_int (f (Some 1))\n' > test/stage_warnings/partial.ml
cat > test/stage_warnings/degraded.ml <<'ML'
type t = { a : bool; mutable b : int option }
let f x = match x with
  | { a = false; _ } -> 0
  | { a = true; b = None } -> 1
  | { a = _; b = _ } when (x.b <- None; false) -> 2
  | { a = true; b = Some y } -> y
let () = print_int (f { a = true; b = None })
ML
if dune build $b test/stage_warnings/partial.exe 2> "$TMPDIR/w8.log"; then fail "a partial match compiled"; fi
grep -q 'Error (warning 8' "$TMPDIR/w8.log" || fail "warning 8 was not the error"
if dune build $b test/stage_warnings/degraded.exe 2> "$TMPDIR/w74.log"; then fail "a degraded match compiled"; fi
grep -q 'Error (warning 74' "$TMPDIR/w74.log" || fail "warning 74 was not the error"
rm -r test/stage_warnings
echo "check warnings 8 and 74 are errors in the $profile stage build"
packages="framework-core framework-db framework-db-pq framework-db-pq-wal framework-db-pq-server"
dune build $b -j 2 framework-core.install framework-db.install framework-db-pq.install \
  framework-db-pq-wal.install framework-db-pq-server.install \
  test/pq_postgres/driver_probe.exe test/pq_postgres/generation_probe.exe
dune install $b --prefix "$S/prefix" $packages
P="$S/prefix"
mkdir -p "$P/libexec"
install -m 0555 _stage/default/test/pq_postgres/driver_probe.exe "$P/libexec/driver-probe"
install -m 0555 _stage/default/test/pq_postgres/generation_probe.exe "$P/libexec/generation-probe"

echo "== negative compilation and installed-package checks ($profile)"
python3 -B test/pq_postgres/check_router_types.py --build-dir _stage
python3 -B test/pq_postgres/check_operator_install.py --profile "$profile" --jobs 2
python3 -B test/pq_postgres/check_driver_install.py --profile "$profile"

echo "== probes against the installed packages ($profile)"
mkdir "$TMPDIR/probes"
cd "$TMPDIR/probes"
for name in pq_sql_server/private_relay_stage.ml pq_sql_server/probe.ml pq_postgres/router_checks.ml \
    pq_postgres/router_tenant_checks.ml pq_postgres/operator_router_probe.ml \
    pq_sql_server/standby_reader_probe.ml pq_sql_server/standby_fence_probe.ml \
    pq_sql_server/tenant_standby_probe.ml pq_containers/router_bridge_probe.ml; do
  cp "$S/src/test/$name" .
done
cp "$S/src/examples/tenant/tenant_notes.mli" "$S/src/examples/tenant/tenant_notes.ml" .
export OCAMLPATH="$P/lib" CAML_LD_LIBRARY_PATH="$P/lib/stublibs:$OPAM_SWITCH_PREFIX/lib/stublibs"
test "$(ocamlfind query framework-db-pq.operator)" = "$P/lib/framework-db-pq/operator" \
  || fail "the operator does not resolve inside the stage"
F="-thread -w +8+74 -warn-error +8+74"
ocamlfind ocamlopt $F -package framework-db-pq-wal.startup,eio_main -linkpkg private_relay_stage.ml \
  -o "$P/libexec/private-relay-bridge-probe"
ocamlfind ocamlopt $F -package framework-db-pq.operator,eio.unix,eio_main -linkpkg probe.ml \
  -o "$P/libexec/private-sql-bridge-probe"
ocamlfind ocamlopt $F -package framework-db-pq.operator,eio.unix,eio_main -linkpkg \
  router_checks.ml router_tenant_checks.ml operator_router_probe.ml -o "$P/libexec/operator-router-probe"
ocamlfind ocamlopt $F -package framework-db-pq.operator,eio.unix,eio_main -linkpkg standby_reader_probe.ml \
  -o "$P/libexec/private-standby-reader-probe"
ocamlfind ocamlopt $F -package framework-db-pq.operator,eio.unix,eio_main -linkpkg standby_fence_probe.ml \
  -o "$P/libexec/private-standby-fence-probe"
ocamlfind ocamlopt $F -package framework-db-pq.operator,eio.unix,eio_main -linkpkg \
  tenant_notes.mli tenant_notes.ml tenant_standby_probe.ml -o "$P/libexec/private-tenant-standby-probe"
ocamlfind ocamlopt $F -package framework-db-pq.operator,eio.unix,eio_main,caqti-eio,uri -linkpkg \
  tenant_notes.mli tenant_notes.ml router_bridge_probe.ml -o "$P/libexec/private-router-bridge-probe"
echo "check bridge, standby, tenant, router, generation and driver probes built against the installed $profile stage"
cd "$S"
for f in $LIBPQ_USERS; do linkage "$f" libpq; done
for f in $NO_SSL; do linkage "$f"; done
echo "check every probe and tool loads the stage libpq by RUNPATH and no SSL or GSSAPI library"
elf_sweep

echo "== manifest"
cd "$S"
records_absent "$S/src"
no_record_copies /
echo "check the record files are still absent from the source tree after the last build step"
helper="$P/lib/framework-db-pq/framework-pq-transport-helper"
relay="$P/lib/framework-db-pq-wal/framework-pq-physical-relay"
pack="$P/bin/framework-pq-pack-generation"
deploy="$P/bin/framework-pq-deployment-probe"
libpq=$(readlink -f "$S/libpq/lib/libpq.so")
for f in "$helper" "$relay" "$pack" "$deploy" "$P/libexec/private-relay-bridge-probe" \
    "$P/libexec/private-standby-reader-probe" "$P/libexec/private-standby-fence-probe" \
    "$P/libexec/private-tenant-standby-probe" "$P/libexec/private-router-bridge-probe" \
    "$P/libexec/private-sql-bridge-probe" "$P/libexec/operator-router-probe" "$P/libexec/generation-probe" \
    "$P/libexec/driver-probe"; do
  test -f "$f" && test -x "$f" || fail "missing executable $f"
done
sha256sum "$helper" "$relay" "$pack" "$deploy" "$P/libexec/private-relay-bridge-probe" \
  "$P/libexec/private-standby-reader-probe" "$P/libexec/private-standby-fence-probe" \
  "$P/libexec/private-tenant-standby-probe" "$P/libexec/private-router-bridge-probe" \
  "$P/libexec/private-sql-bridge-probe" "$P/libexec/operator-router-probe" "$P/libexec/generation-probe" \
  "$P/libexec/driver-probe" "$libpq" > "$S/stage-artifacts.sha256"
python3 -B - "$S/stage-manifest.json" <<PY
import json, sys
record = {"schema_version": """ + str(stage_manifest.SCHEMA_VERSION) + r""", "profile": "$profile",
          "revision": "$revision", "archive_sha256": "$archive",
          "source_digest": "$source_digest", "source_exclusions": """ + json.dumps(list(stage_manifest.EXCLUDED)) + r""",
          "source_records_absent": """ + json.dumps(list(stage_manifest.EXCLUDED)) + r""",
          "packages": "$packages".split(), "ocaml": "$(ocamlc -version)", "dune": "$(dune --version)",
          "postgresql_binding": "5.4.0+framework1",
          "libpq": {"version": "15.20", "ssl": False, "sha256": "$(sha "$libpq")"},
          "digests": {"helper": "$(sha "$helper")", "relay": "$(sha "$relay")", "pack_generation": "$(sha "$pack")",
                      "deployment_probe": "$(sha "$deploy")",
                      "relay_bridge_probe": "$(sha "$P/libexec/private-relay-bridge-probe")",
                      "sql_bridge_probe": "$(sha "$P/libexec/private-sql-bridge-probe")",
                      "router_probe": "$(sha "$P/libexec/operator-router-probe")",
                      "generation_probe": "$(sha "$P/libexec/generation-probe")",
                      "driver_probe": "$(sha "$P/libexec/driver-probe")",
                      "standby_reader_probe": "$(sha "$P/libexec/private-standby-reader-probe")",
                      "standby_fence_probe": "$(sha "$P/libexec/private-standby-fence-probe")",
                      "tenant_standby_probe": "$(sha "$P/libexec/private-tenant-standby-probe")",
                      "router_bridge_probe": "$(sha "$P/libexec/private-router-bridge-probe")"}}
open(sys.argv[1], "w").write(json.dumps(record, indent=2, sort_keys=True) + "\n")
PY
rm -rf "$S/src/_stage" "$TMPDIR" "$OPAMROOT/download-cache"
touch "$S/build-complete"
du -sh "$S"
echo "check build-complete"
"""

# Read-only checks of a finished stage volume. `verify_script(stage)` prefixes STAGE.
VERIFY = r"""set -eu
fail() { echo "$*" >&2; exit 1; }
""" + LINKAGE + RECORD_CHECKS + r"""
cd "$STAGE"
test -f build-complete || fail "no build-complete marker"
test -f src/dune-project || fail "no extracted source tree"
records_absent "$STAGE/src"
test -f stage-manifest.json || fail "no stage-manifest.json"
sha256sum -c --quiet stage-artifacts.sha256 || fail "stage-artifacts.sha256 does not match"
for f in prefix/libexec/private-relay-bridge-probe prefix/libexec/private-sql-bridge-probe \
    prefix/libexec/private-standby-reader-probe prefix/libexec/private-standby-fence-probe \
    prefix/libexec/private-tenant-standby-probe prefix/libexec/private-router-bridge-probe \
    prefix/libexec/operator-router-probe prefix/libexec/driver-probe prefix/libexec/generation-probe \
    prefix/bin/framework-pq-deployment-probe prefix/bin/framework-pq-pack-generation \
    prefix/lib/framework-db-pq/framework-pq-transport-helper prefix/lib/framework-db-pq-wal/framework-pq-physical-relay; do
  test -f "$f" && test -x "$f" || fail "missing executable $f"
done
for p in framework-core framework-db framework-db-pq framework-db-pq-wal framework-db-pq-server; do
  test -f "prefix/lib/$p/dune-package" || fail "package $p is not installed"
done
if grep -q '^#define USE_OPENSSL 1' libpq/include/pg_config.h; then fail "libpq has SSL"; fi
test "$(libpq/bin/pg_config --version)" = "PostgreSQL 15.20" || fail "libpq is not 15.20"
for f in $LIBPQ_USERS; do linkage "$f" libpq; done
for f in $NO_SSL; do linkage "$f"; done
elf_sweep
echo "check build-complete, stage-artifacts.sha256, five packages, probes and a non-SSL libpq 15.20"
echo "check the record files $RECORDS are absent from the stage source tree"
echo "check every probe and tool loads $STAGE/libpq/lib/libpq.so.5 by RUNPATH and no SSL or GSSAPI library"
"""


class StageBuildError(Exception):
    def __init__(self, reason, detail=""):
        super().__init__(reason)
        self.reason = reason
        self.detail = detail


def verify_script(stage=STAGE):
    return engine_module.stage_prefix(stage) + VERIFY


def _digest(path, algorithm):
    value = hashlib.new(algorithm)
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(_CHUNK), b""):
            value.update(block)
    return value.hexdigest()


def verify_toolchain(sources, pins=TOOLCHAIN):
    """Map each pinned name to one regular file in `sources` (a directory or a list) matching every pinned digest."""
    directories = [Path(sources)] if isinstance(sources, (str, Path)) else [Path(s) for s in sources]
    found = {}
    for name, digests in pins.items():
        present = [d / name for d in directories if os.path.lexists(d / name)]
        if not present:
            raise StageBuildError(f"missing:{name}")
        if len(present) > 1:
            raise StageBuildError(f"ambiguous:{name}")
        path = present[0]
        if not stat.S_ISREG(os.lstat(path).st_mode):
            raise StageBuildError(f"not_regular:{name}")
        for algorithm, value in digests.items():
            if _digest(path, algorithm) != value:
                raise StageBuildError(f"digest_mismatch:{name}", f"{algorithm} differs")
        found[name] = path
    return found


def key_expiry(colons, fingerprint):
    """The expiry (seconds since the epoch) of the key or subkey `fingerprint` in `gpg --with-colons`
    output, 0 when it never expires, or None when the key is not listed."""
    expiry = None
    for line in colons.splitlines():
        fields = line.split(":")
        if fields[0] in ("pub", "sub"):
            expiry = int(fields[6]) if len(fields) > 6 and fields[6].isdigit() else 0
        elif fields[0] == "fpr" and len(fields) > 9 and fields[9] == fingerprint and expiry is not None:
            return expiry
    return None


def signature_verdict(status, colons, returncode, fingerprint=OPAM_KEY_FINGERPRINT):
    """Accept a GOODSIG, or an EXPKEYSIG made before the signing key expired, by `fingerprint` only.

    Fix round 1, M5: the opam release key expires on 2027-02-04. A signature made
    while the key was valid stays acceptable after that date; a signature made on
    or after it, a revoked key, an expired signature or another key is refused.
    Returns the signing key's fingerprint.
    """
    lines = status.splitlines()
    valid = [line.split() for line in lines if line.startswith("[GNUPG:] VALIDSIG ")]
    refused = ("[GNUPG:] BADSIG ", "[GNUPG:] ERRSIG ", "[GNUPG:] REVKEYSIG ", "[GNUPG:] EXPSIG ")
    if returncode or len(valid) != 1 or any(line.startswith(refused) for line in lines):
        raise StageBuildError("opam_signature_invalid", status[-500:])
    signer, created, primary = valid[0][2], valid[0][4], valid[0][-1]
    if signer != fingerprint or primary != fingerprint or not created.isdigit():
        raise StageBuildError("opam_signature_invalid", f"signed by {signer} (primary {primary})")
    if any(line.startswith("[GNUPG:] GOODSIG ") for line in lines):
        return signer
    if any(line.startswith("[GNUPG:] EXPKEYSIG ") for line in lines):
        expiry = key_expiry(colons, signer)
        if expiry and int(created) < expiry:
            return signer
        raise StageBuildError("opam_signature_after_key_expiry",
                              f"signature made {created}, key expiry {expiry}")
    raise StageBuildError("opam_signature_invalid", status[-500:])


def verify_signature(binary, signature, key, gpg="gpg", gpgconf="gpgconf"):
    """Verify the opam binary's detached signature with the pinned key in a throwaway GnuPG home.

    Every daemon started for the home (gpg-agent, keyboxd) is stopped before it is removed.
    """
    if _digest(key, "sha256") != OPAM_KEY_SHA256:
        raise StageBuildError("opam_key_mismatch")
    if _digest(signature, "sha256") != OPAM_SIGNATURE[1]:
        raise StageBuildError("opam_signature_file_mismatch")
    with tempfile.TemporaryDirectory(prefix="fw-gpg-") as home:
        os.chmod(home, 0o700)
        env = {"GNUPGHOME": home, "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "LC_ALL": "C"}
        try:
            subprocess.run([gpg, "--batch", "--import", str(key)], env=env, capture_output=True, check=True,
                           timeout=60)
            result = subprocess.run([gpg, "--batch", "--status-fd", "1", "--verify", str(signature), str(binary)],
                                    env=env, capture_output=True, text=True, timeout=60)
            colons = subprocess.run([gpg, "--batch", "--with-colons", "--fixed-list-mode", "--list-keys",
                                     OPAM_KEY_FINGERPRINT], env=env, capture_output=True, text=True, timeout=60)
        finally:
            subprocess.run([gpgconf, "--homedir", home, "--kill", "all"], env=env, capture_output=True,
                           timeout=60, check=False)
    return signature_verdict(result.stdout, colons.stdout, result.returncode)


def cache_path(digests):
    value = digests["sha256"]
    return f"sha256/{value[:2]}/{value}"


# Fix round 1, M8: every git call runs with stage_manifest.git_env(), so an
# inherited GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE never redirects it.
def commit_revision(root, revision):
    """The full commit id of an explicitly named, committed revision."""
    if not _REVISION.fullmatch(revision or ""):
        raise StageBuildError("revision_not_committed", "name the revision by its full commit id")
    found = stage_manifest.git(root, "rev-parse", "--verify", "--quiet", f"{revision}^{{commit}}", timeout=20)
    if found.returncode or found.stdout.strip() != revision:
        raise StageBuildError("revision_not_committed", f"{revision} is not a commit in {root}")
    return revision


def git_archive(root, revision):
    result = stage_manifest.git(root, "archive", "--format=tar", revision, text=False, timeout=300)
    if result.returncode:
        raise StageBuildError("git_archive_failed", result.stderr.decode(errors="replace")[-300:])
    return result.stdout


# Fix round 3, M-b: the attributes with which git converts a file's bytes when it
# writes or archives it, or leaves it out of an archive.
CONVERTING_ATTRIBUTES = ("filter", "text", "eol", "crlf", "ident", "working-tree-encoding",
                         "export-ignore", "export-subst")


def converting_attributes(root, revision, paths):
    """[(path, attribute, value)] of every CONVERTING_ATTRIBUTES set, unset or valued on a path, read the
    way `git archive` reads them (the revision's .gitattributes, info/attributes and core.attributesFile)."""
    if not paths:
        return []
    found = stage_manifest.git(root, "check-attr", "--source", revision, "-z", "--stdin", *CONVERTING_ATTRIBUTES,
                               text=False, timeout=120, data=b"".join(p.encode("utf-8", "surrogateescape") + b"\0"
                                                                      for p in paths))
    fields = found.stdout.split(b"\0")
    if found.returncode or len(fields) != 3 * len(paths) * len(CONVERTING_ATTRIBUTES) + 1 or fields[-1]:
        raise StageBuildError("archive_not_tree", "the attributes of the revision could not be read")
    triples = [tuple(f.decode("utf-8", "surrogateescape") for f in fields[at:at + 3])
               for at in range(0, len(fields) - 1, 3)]
    return [triple for triple in triples if triple[2] != "unspecified"]


def check_archive(root, revision, archive):
    """Refuse an archive that is not exactly the revision's tree.

    Fix round 2, I-1: `git archive` applies `export-ignore` and `export-subst`
    from the tree's .gitattributes and from the checkout's info/attributes, so the
    streamed bytes could differ from the tree the source digest names. Every
    regular file and link of the archive must be a tree entry with the same object
    id and executable bit, every tree blob and link must be in the archive, and
    every gitlink must appear as a directory. Fix round 3, M-b: any attribute
    with which git converts bytes or leaves a file out (CONVERTING_ATTRIBUTES:
    filter, text, eol, crlf, ident, working-tree-encoding, export-ignore,
    export-subst) on any path of the revision is refused too, whether or not it
    changed these bytes.
    """
    entries = stage_manifest.tree_entries(root, f"{revision}^{{tree}}")
    found = stage_manifest.git(root, "rev-parse", "--show-object-format", timeout=20)
    algorithm = found.stdout.strip()
    if entries is None or found.returncode or algorithm not in ("sha1", "sha256"):
        raise StageBuildError("archive_not_tree", f"the tree of {revision} could not be read")
    converting = converting_attributes(root, revision, [path for mode, kind, oid, path in entries])
    if converting:
        raise StageBuildError("archive_not_tree", "git converts or drops these paths: " + " ".join(
            f"{path}:{attribute}={value}" for path, attribute, value in converting[:5]))
    expected = {path: (mode, oid) for mode, kind, oid, path in entries if kind != "commit"}
    gitlinks = {path for mode, kind, oid, path in entries if kind == "commit"}
    members, directories = {}, set()
    try:
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as tar:
            for member in tar:
                name = member.name.rstrip("/")
                if member.isdir():
                    directories.add(name)
                    continue
                if member.issym():
                    data, mode = member.linkname.encode("utf-8", "surrogateescape"), "120000"
                elif member.isreg():
                    data, mode = tar.extractfile(member).read(), "100755" if member.mode & 0o100 else "100644"
                else:
                    raise StageBuildError("archive_not_tree", f"{name} is neither a file, a link nor a directory")
                if name in members:
                    raise StageBuildError("archive_not_tree", f"{name} appears twice")
                members[name] = (mode, hashlib.new(algorithm, b"blob %d\0" % len(data) + data).hexdigest())
    except tarfile.TarError as error:
        raise StageBuildError("archive_not_tree", f"unreadable archive: {error}") from None
    if members != expected or not gitlinks <= directories:
        differing = sorted(set(members) ^ set(expected) | {p for p in members if members[p] != expected.get(p)})
        raise StageBuildError("archive_not_tree", "the archive differs from the tree at: "
                              + " ".join((differing + sorted(gitlinks - directories))[:5]))


def git_show(root, revision, path, text=True):
    result = stage_manifest.git(root, "show", f"{revision}:{path}", text=text)
    if result.returncode:
        raise StageBuildError("git_show_failed", f"{revision}:{path}")
    return result.stdout


def driver_committed(root, revision, driver=None):
    """Refuse a build whose driver (BUILD_SCRIPT, VERIFY) is not the revision's own build_stage.py."""
    driver = Path(__file__).resolve() if driver is None else Path(driver)
    if git_show(root, revision, "test/pq_containers/build_stage.py", text=False) != driver.read_bytes():
        raise StageBuildError("driver_not_committed", "build_stage.py differs from the revision being staged")


def stage_source_digest(root, revision):
    """The revision's source digest; a tree the binder does not model is refused (stage_source_unmodelled)."""
    try:
        digest = stage_manifest.source_digest(root, revision)
    except stage_manifest.StageError as error:
        raise StageBuildError(error.reason, error.detail) from None
    if digest is None:
        raise StageBuildError("stage_sources_missing", f"the tree of {revision} could not be read")
    return digest


def input_tar(files):
    """A root-owned tar (bytes) of {relative name: bytes} under INPUT_DIR, dated 0."""
    buffer = io.BytesIO()
    prefix = INPUT_DIR.strip("/")
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
        directories = {prefix}
        for name in files:
            parts = name.split("/")[:-1]
            directories.update(prefix + "/" + "/".join(parts[:i + 1]) for i in range(len(parts)))
        for directory in sorted(directories):
            info = tarfile.TarInfo(directory)
            info.type, info.mode = tarfile.DIRTYPE, 0o755
            archive.addfile(info)
        for name in sorted(files):
            info = tarfile.TarInfo(f"{prefix}/{name}")
            info.size, info.mode = len(files[name]), 0o555 if name in ("opam", SCRIPT_NAME) else 0o444
            archive.addfile(info, io.BytesIO(files[name]))
    return buffer.getvalue()


def inputs_manifest(files):
    return "".join(f"{hashlib.sha256(files[name]).hexdigest()}  {name}\n" for name in sorted(files))


def container_arguments():
    """Resource and security arguments of the stage container. No capability is added back."""
    return ["--network", "none", "--memory", "3g", "--memory-swap", "3g", "--cpus", "2", "--pids-limit", "1024",
            "--security-opt", "no-new-privileges", "--cap-drop", "ALL", "--restart", "no",
            "--env", "TAR_OPTIONS=--no-same-owner"]


def mounts(inputs_volume, native_volume, stage_volume):
    return ["--mount", f"type=volume,src={inputs_volume},dst=/inputs,readonly",
            "--mount", f"type=volume,src={native_volume},dst=/opt/framework-pq,readonly",
            "--mount", f"type=volume,src={stage_volume},dst={STAGE}"]


def recipe(image_id, revision, profile, input_digests):
    record = json.dumps({"image": image_id, "revision": revision, "profile": profile, "inputs": input_digests,
                         "container": container_arguments(), "tree_format": engine_module.TREE_FORMAT,
                         "script": hashlib.sha256(BUILD_SCRIPT.encode()).hexdigest()}, sort_keys=True)
    return hashlib.sha256(record.encode()).hexdigest()


def linux_packages(export_text):
    """The export's installed packages for Linux: without ocaml-system (the compiler comes from COMPILER)."""
    return [p for p in inputs_module.installed_packages(export_text) if not p.startswith("ocaml-system.")]


def cache_listing(files, links=None):
    """The listing of a download cache: a sha256sum line per file ({relative name: bytes}) and a
    `link  NAME -> TARGET` line per link ({relative name: target}), sorted by name."""
    lines = {name: f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in files.items()}
    lines.update({name: f"link  {name} -> {target}\n" for name, target in (links or {}).items()})
    return "".join(lines[name] for name in sorted(lines))


def opam_inputs(root, pins):
    """The opam-repository snapshot and the download cache, read once and checked against their pins.

    Fix round 1, I3: both come from the host checkout's .opam-root, which is
    mutable, so the bytes read here must match the SHA-256 of the snapshot and the
    SHA-256 of the cache listing pinned in artifacts.json `stage_inputs` before
    anything is streamed. opam's own links between checksum entries are listed
    (with their targets) but never streamed; any other non-regular entry is refused.
    """
    snapshot = (Path(root) / pins["opam_repository"]["path"]).read_bytes()
    if hashlib.sha256(snapshot).hexdigest() != pins["opam_repository"]["sha256"]:
        raise StageBuildError("opam_snapshot_mismatch", "the opam-repository snapshot differs from its pin")
    cache_root = Path(root) / pins["download_cache"]["path"]
    cache, links = {}, {}
    for path in sorted(cache_root.rglob("*")):
        name = path.relative_to(cache_root).as_posix()
        mode = os.lstat(path).st_mode
        if stat.S_ISLNK(mode):
            links[name] = os.readlink(path)
        elif stat.S_ISREG(mode):
            cache[name] = path.read_bytes()
        elif not stat.S_ISDIR(mode):
            raise StageBuildError("download_cache_mismatch", f"{name} is not a file, link or directory")
    listing = cache_listing(cache, links)
    if hashlib.sha256(listing.encode()).hexdigest() != pins["download_cache"]["listing_sha256"]:
        raise StageBuildError("download_cache_mismatch", "the download cache differs from its pinned listing")
    return snapshot, cache


def record_digests(archive):
    """The SHA-256 of each record file (stage_manifest.EXCLUDED) the archive holds, in EXCLUDED order.

    Fix round 7: the build extracts the archive with the record members left out, so a record path
    that is not a regular file (a link, or a directory for a gitlink) would silently drop a bound
    entry from the build tree; it is refused instead (record_not_regular). The digests let the build
    container check that no file in it is a copy of a record file; they are digests, not content.
    """
    found = {}
    try:
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as tar:
            for member in tar:
                name = member.name.rstrip("/")
                if name in stage_manifest.EXCLUDED:
                    if not member.isreg():
                        raise StageBuildError("record_not_regular", f"{name} is not a regular file in the revision")
                    found[name] = hashlib.sha256(tar.extractfile(member).read()).hexdigest()
    except tarfile.TarError as error:
        raise StageBuildError("archive_not_tree", f"unreadable archive: {error}") from None
    return [found[name] for name in stage_manifest.EXCLUDED if name in found]


def extracted_tree_digest(archive):
    """The digest of the tree the build must extract from `archive`: its members minus the record files.

    Fix round 8, M-c: the build lists the extracted tree with TREE_LIST and compares it with this, so a tar
    that writes part of the tree (or more) and exits 0 fails. One NUL-terminated (path, kind, detail) triple
    per directory (d), file (f, or x when the owner may execute it, with its SHA-256) and link (l, with its
    target), sorted by path, after the line `framework-stage-tree 1`.
    """
    entries = []
    try:
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as tar:
            for member in tar:
                name = member.name.rstrip("/")
                if any(name == r or name.startswith(r + "/") for r in stage_manifest.EXCLUDED):
                    continue
                path = name.encode("utf-8", "surrogateescape")
                if member.isdir():
                    entries.append((path, b"d", b""))
                elif member.issym():
                    entries.append((path, b"l", member.linkname.encode("utf-8", "surrogateescape")))
                elif member.isreg():
                    data = tar.extractfile(member).read()
                    entries.append((path, b"x" if member.mode & 0o100 else b"f", hashlib.sha256(data).hexdigest().encode()))
                else:
                    raise StageBuildError("archive_not_tree", f"{name} is neither a file, a link nor a directory")
    except tarfile.TarError as error:
        raise StageBuildError("archive_not_tree", f"unreadable archive: {error}") from None
    listing = b"framework-stage-tree 1\n" + b"".join(b"\0".join(e) + b"\0" for e in sorted(entries))
    return hashlib.sha256(listing).hexdigest()


def stage_inputs(root, revision, toolchain, pins):
    """({relative name: bytes} copied into the container, the git archive, its digest, the record digests).

    Fix round 7: the archive is not one of the copied files; build() streams it into the build
    script's standard input, so no archive file ever exists in the container.
    """
    archive = git_archive(root, revision)
    check_archive(root, revision, archive)
    records = record_digests(archive)
    snapshot, cache = opam_inputs(root, pins)
    files = {"opam": toolchain["opam-2.6.1-arm64-linux"].read_bytes(),
             "repo/default.tar.gz": snapshot,
             "packages": ("\n".join(linux_packages(git_show(root, revision, "dependencies.opam.export"))) + "\n").encode(),
             "revision": (revision + "\n").encode(), SCRIPT_NAME: BUILD_SCRIPT.encode()}
    for name, data in cache.items():
        files["download-cache/" + name] = data
    for name in CACHED_SOURCES:
        files["download-cache/" + cache_path(TOOLCHAIN[name])] = toolchain[name].read_bytes()
    files[INPUTS_MANIFEST] = inputs_manifest(files).encode()
    archive_sha256 = hashlib.sha256(archive).hexdigest()
    copied = {hashlib.sha256(data).hexdigest() for data in files.values()}
    if "source.tar" in files or copied & {archive_sha256, *records}:
        raise StageBuildError("record_in_inputs", "a copied input is the source archive or a record file")
    return files, archive, archive_sha256, records


def verify_output(engine, image_id, volume, key, token):
    result = engine.run("run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                        *engine_module.HELPER_SECURITY, "--label", f"{key}={token}",
                        "--mount", f"type=volume,src={volume},dst={STAGE},readonly",
                        "--entrypoint", "/bin/sh", image_id, "-c", verify_script(), check=False, timeout=600)
    if result.returncode:
        raise StageBuildError("verify_failed", (result.stdout + result.stderr)[-2000:])
    return result.stdout


def seal_output(engine, image_id, volume, key, token):
    result = engine.run("run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                        *engine_module.HELPER_SECURITY, "--label", f"{key}={token}",
                        "--mount", f"type=volume,src={volume},dst={STAGE}",
                        "--entrypoint", "/bin/sh", image_id, "-c", engine_module.seal_script(STAGE),
                        check=False, timeout=1800)
    words = result.stdout.split()
    if result.returncode or len(words) != 2 or words[0] != "sealed":
        raise StageBuildError("seal_failed", (result.stdout + result.stderr)[-2000:])
    return words[1]


def remove_stage_volume(engine, name):
    found = engine.run("volume", "inspect", name, check=False)
    if found.returncode:
        return
    labels = json.loads(found.stdout)[0].get("Labels") or {}
    if labels.get(inputs_module.ARTIFACT_KEY) != "stage":
        raise StageBuildError("foreign_volume", f"{name} is not a stage volume")
    engine.run("volume", "rm", name, timeout=120)


def build(engine, artifacts, root, revision, profile, toolchain_dirs, log, out=sys.stdout):
    if profile not in PROFILES:
        raise StageBuildError("unknown_profile")
    revision = commit_revision(root, revision)
    driver_committed(root, revision)
    source_digest = stage_source_digest(root, revision)
    toolchain = verify_toolchain(toolchain_dirs)
    image_id = artifacts["build_image"]["id"]
    engine.image(image_id)
    pins = artifacts["inputs"]
    engine.artifact(image_id, "inputs", pins["volume"], pins["manifest"], pins["sha256"])
    native = artifacts["native"]
    engine.artifact(image_id, "native", native["volume"], native["manifest"], native["sha256"], sealed=True)
    files, archive, archive_sha256, records = stage_inputs(root, revision, toolchain, artifacts["stage_inputs"])
    digests = {"inputs_manifest": hashlib.sha256(files[INPUTS_MANIFEST]).hexdigest(), "native": native["sha256"],
               "inputs_volume": pins["sha256"], "source_digest": source_digest}
    stage_recipe = recipe(image_id, revision, profile, digests)
    name = stage_manifest.volume_name(revision, profile)
    if inputs_module.volume_exists(engine, name):
        raise StageBuildError("output_volume_exists", f"{name} already exists; remove it by label to rebuild")
    engine.run("volume", "create", "--label", f"{inputs_module.ARTIFACT_KEY}=stage",
               "--label", f"{inputs_module.MANIFEST_KEY}={stage_recipe}", name)
    key, token = engine_module.new_label()
    try:
        # Fix round 7: --interactive keeps the container's standard input open until the
        # streamed archive ends (docker sets StdinOnce, so its end closes it).
        created = engine.output("container", "create", "--pull=never", "--interactive", *container_arguments(),
                                "--label", f"{key}={token}", *mounts(pins["volume"], native["volume"], name),
                                "--entrypoint", "/bin/sh", image_id, f"{INPUT_DIR}/{SCRIPT_NAME}",
                                profile, revision, archive_sha256, source_digest, " ".join(records),
                                extracted_tree_digest(archive)).strip()
        try:
            engine.run("cp", "-", f"{created}:/", data=input_tar(files), binary=True, timeout=600)
            started = engine.run("container", "start", "--attach", "--interactive", created, check=False,
                                 timeout=BUILD_TIMEOUT, data=archive, binary=True)
            log.write(started.stdout.decode("utf-8", "replace"))
            log.write(started.stderr.decode("utf-8", "replace"))
            log.flush()
            status = int(engine.inspect("container", created)[0]["State"].get("ExitCode", started.returncode))
        finally:
            engine.run("container", "rm", "--force", created, check=False, timeout=120)
        if status:
            raise StageBuildError("build_failed", f"exit {status}")
        checks = verify_output(engine, image_id, name, key, token)
        print(checks.rstrip(), file=out)
        manifest = stage_manifest.parse(stage_manifest.read_manifest(engine, image_id, name))
        if ((manifest["revision"], manifest["archive_sha256"], manifest["profile"], manifest["source_digest"],
             manifest["source_exclusions"], manifest["source_records_absent"])
                != (revision, archive_sha256, profile, source_digest, list(stage_manifest.EXCLUDED),
                    list(stage_manifest.EXCLUDED))):
            raise StageBuildError("manifest_mismatch")
        tree = seal_output(engine, image_id, name, key, token)
        engine.artifact(image_id, f"stage-{profile}", name, engine_module.TREE_MANIFEST, tree, sealed=True)
        print(f"check sealed {engine_module.TREE_MANIFEST} {tree} and {engine_module.VERIFIED_MARKER}", file=out)
    except BaseException:
        remove_stage_volume(engine, name)
        raise
    finally:
        engine.cleanup(key, token)
    return {"name": f"stage-{profile}", "kind": "stage", "volume": name, "manifest": engine_module.TREE_MANIFEST,
            "sha256": tree, "sealed": True, "marker": engine_module.VERIFIED_MARKER, "revision": revision,
            "profile": profile, "source_digest": source_digest,
            "source_exclusions": list(stage_manifest.EXCLUDED),
            "source_records_absent": list(stage_manifest.EXCLUDED), "archive_sha256": archive_sha256,
            "recipe": stage_recipe,
            "container": container_arguments(), "ocaml": manifest["ocaml"], "dune": manifest["dune"],
            "libpq": manifest["libpq"], "digests": manifest["digests"]}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--context")
    parser.add_argument("--root", type=Path, default=ROOT,
                        help="the git checkout to archive (read only; also supplies .opam-root inputs)")
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("build")
    run.add_argument("revision")
    run.add_argument("profile", choices=PROFILES)
    run.add_argument("--toolchain", type=Path, action="append", required=True)
    run.add_argument("--log", type=Path, required=True)
    run.add_argument("--key", type=Path, required=True, help="the opam release key (opam-dev-pubkey.pgp)")
    run.add_argument("--signature", type=Path, required=True, help="opam-2.6.1-arm64-linux.sig")
    run.add_argument("--record", action="store_true", help="write the stage record into artifacts.json")
    signature = commands.add_parser("verify-signature")
    signature.add_argument("--toolchain", type=Path, action="append", required=True)
    signature.add_argument("--key", type=Path, required=True)
    signature.add_argument("--signature", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "verify-signature":
            found = verify_toolchain(args.toolchain, {"opam-2.6.1-arm64-linux": TOOLCHAIN["opam-2.6.1-arm64-linux"]})
            fingerprint = verify_signature(found["opam-2.6.1-arm64-linux"], args.signature, args.key)
            print(f"PASS opam signature VALIDSIG {fingerprint}")
            return 0
        found = verify_toolchain(args.toolchain)
        fingerprint = verify_signature(found["opam-2.6.1-arm64-linux"], args.signature, args.key)
        print(f"check opam signature VALIDSIG {fingerprint}")
        artifacts = json.loads(ARTIFACTS.read_text())
        engine = engine_module.connect(args.context)
        suffix = "".join(f" residual={item}" for item in engine.residuals)
        with open(args.log, "w") as log:
            record = build(engine, artifacts, args.root.resolve(), args.revision, args.profile, args.toolchain, log)
        print(json.dumps(record, indent=2))
        if args.record:
            artifacts = json.loads(ARTIFACTS.read_text())
            artifacts.setdefault("stages", {})[args.profile] = record
            ARTIFACTS.write_text(json.dumps(artifacts, indent=2) + "\n")
        print(f"PASS stage-build {record['volume']} sha256={record['sha256']}{suffix}")
        return 0
    except (StageBuildError, stage_manifest.StageError, inputs_module.InputError) as error:
        if error.detail:
            print(f"refused: {error.detail}", file=sys.stderr)
        print(f"FAILED stage-build: {error.reason}")
        return 1
    except (engine_module.Skip, engine_module.Refused) as error:
        print(f"FAILED stage-build: engine {error.reason}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
