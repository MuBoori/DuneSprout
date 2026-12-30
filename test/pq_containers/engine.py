"""Select and pin a local container engine for the PostgreSQL container fixtures.

The context comes from an explicit --context, then FRAMEWORK_CONTAINER_CONTEXT,
then `colima`. DOCKER_* variables are never honoured and never reach the CLI.
The context endpoint must be a Unix socket at $HOME/.colima/<profile>/docker.sock
or $HOME/.docker/run/docker.sock. Its real path is resolved; the socket must be
owned by the current user and not group- or world-writable, and every real
parent up to / must be owned by the user or root and not group- or
world-writable (a root-owned sticky directory such as /private/tmp is allowed).
An access control list entry that grants access (macOS extended ACL, Linux
POSIX ACL) anywhere on that chain is refused, since mode bits do not describe it.
Owner and mode prove nothing on a mount that ignores ownership (macOS
`noowners`, statfs MNT_IGNORE_OWNERSHIP), so such a socket is refused unless
FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1; then the engine carries the
`noowners-socket` residual, which every evidence line made with it states. A
mount that cannot be classified, or whose filesystem synthesizes or forwards
ownership (FAT, exFAT, NTFS, FUSE, 9p, virtiofs, and on macOS any network or
FUSE type statfs reports), is refused even with that setting. After the check every call names the real socket path with --host.

Outcomes are closed codes. Skip codes mean the engine or its inputs are not
available; Refused codes are failures in every mode.
"""
import ctypes
import errno
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import struct
import subprocess
import sys

DEFAULT_CONTEXT = "colima"
MIN_SERVER_MAJOR = 28
LABEL_KEY = "framework.fixture.pq-containers"
FIXTURE_SUBNET = "172.30.249.0/24"
SKIP_CODES = ("engine_cli_absent", "context_absent", "engine_unreachable", "engine_too_old",
              "image_absent", "artifacts_absent", "subnet_in_use", "engine_resources")
FAIL_CODES = ("context_not_local_unix", "socket_ownership_unenforced", "invalid_trust_noowners",
              "image_id_mismatch", "artifact_digest_mismatch", "invalid_mode", "stage_revision_mismatch",
              "stage_revision_unknown", "stage_source_dirty", "stage_source_unmodelled")
TRUST_NOOWNERS = "FRAMEWORK_CONTAINER_TRUST_NOOWNERS"
NOOWNERS_RESIDUAL = "noowners-socket"
NOOWNERS_STATEMENT = ("the engine socket is on a mount that ignores file ownership, so its owner and mode "
                      "prove nothing; another local user could replace it "
                      f"(allowed by {TRUST_NOOWNERS}=1 on a single-user host)")
# macOS <sys/mount.h>: struct statfs (64-bit inode layout) and MNT_IGNORE_OWNERSHIP.
# Offsets checked with offsetof against the SDK: f_flags 64, f_fstypename 72 (16 bytes), f_mntonname 88.
MNT_IGNORE_OWNERSHIP = 0x00200000
MNT_LOCAL = 0x00001000
STATFS_SIZE = 2168
STATFS_FLAGS_OFFSET = 64
STATFS_FSTYPENAME_OFFSET = 72
_MFSTYPENAMELEN = 16
STATFS_MNTONNAME_OFFSET = 88
_MAXPATHLEN = 1024
_SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
_UNTOUCHED_FS = frozenset({"autofs", "nfs", "smbfs", "afpfs", "webdav", "cifs", "fuse.sshfs"})
# Owner and mode on these are synthesized from mount options or forwarded from another system.
_UNRELIABLE_FS = frozenset({"vfat", "msdos", "exfat", "ntfs", "ntfs3", "9p", "virtiofs", "macfuse", "osxfuse"})
# statfs f_fstypename values whose owner and mode come from another system (network or FUSE mounts).
_NETWORK_FS = frozenset({"nfs", "smbfs", "afpfs", "webdav", "cifs", "autofs"})
# macOS statfs types whose owner and mode are stored locally; anything else is unclassified.
_OWNER_FS = frozenset({"apfs", "hfs"})
ACL_TYPE_EXTENDED = 0x00000100
_MOUNT_LINE = re.compile(r"^(?P<source>.+?) on (?P<point>/.*?) (?:type (?P<type>\S+) )?\((?P<options>[^()]*)\)$")
_CONTEXT_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.+-]{0,63}")
_PROFILE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}")
_IMAGE_ID = re.compile(r"sha256:[0-9a-f]{64}")
_TOKEN = re.compile(r"[0-9a-f]{8,64}")
_LABEL_KEY = re.compile(r"[a-z0-9][a-z0-9.-]{0,127}")


class Skip(Exception):
    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


class Refused(Exception):
    def __init__(self, reason, detail=""):
        super().__init__(f"{reason}: {detail}" if detail else reason)
        self.reason = reason
        self.detail = detail


def scrubbed_env(environ):
    return {key: value for key, value in environ.items() if not key.startswith("DOCKER_")}


def resolve_context(explicit, environ):
    return explicit or environ.get("FRAMEWORK_CONTAINER_CONTEXT") or DEFAULT_CONTEXT


def allowed_socket(endpoint, home):
    """Return the socket path for an allowlisted endpoint, or refuse."""
    if not isinstance(endpoint, str) or not endpoint.startswith("unix://"):
        raise Refused("context_not_local_unix", "endpoint is not a unix:// socket")
    raw = endpoint[len("unix://"):]
    path = Path(raw)
    if not path.is_absolute() or os.path.normpath(raw) != raw:
        raise Refused("context_not_local_unix", "endpoint path is not absolute and normal")
    try:
        relative = path.relative_to(home)
    except ValueError:
        raise Refused("context_not_local_unix", "endpoint is outside $HOME") from None
    parts = relative.parts
    if parts == (".docker", "run", "docker.sock"):
        return path
    if len(parts) == 3 and parts[0] == ".colima" and _PROFILE.fullmatch(parts[1]) and parts[2] == "docker.sock":
        return path
    raise Refused("context_not_local_unix", "endpoint is not an allowlisted engine socket")


def trust_noowners(environ):
    """True only for the exact value 1; unset or empty is False; anything else is refused."""
    value = environ.get(TRUST_NOOWNERS, "")
    if value == "":
        return False
    if value == "1":
        return True
    raise Refused("invalid_trust_noowners", f"{TRUST_NOOWNERS} must be unset or exactly 1")


def parse_statfs(buffer):
    """Return (f_flags, f_mntonname, f_fstypename) from a macOS struct statfs buffer."""
    if len(buffer) < STATFS_SIZE:
        raise ValueError("short statfs buffer")
    flags = struct.unpack_from("=I", buffer, STATFS_FLAGS_OFFSET)[0]
    name = bytes(buffer[STATFS_MNTONNAME_OFFSET:STATFS_MNTONNAME_OFFSET + _MAXPATHLEN]).split(b"\0", 1)[0]
    fstype = bytes(buffer[STATFS_FSTYPENAME_OFFSET:STATFS_FSTYPENAME_OFFSET + _MFSTYPENAMELEN]).split(b"\0", 1)[0]
    return flags, os.fsdecode(name), os.fsdecode(fstype)


def darwin_statfs(path):
    """statfs(2) on macOS as (flags, mount point, fs type name), or None when unavailable."""
    if sys.platform != "darwin":
        return None
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        for symbol in ("statfs$INODE64", "statfs"):
            try:
                function = getattr(libc, symbol)
                break
            except AttributeError:
                function = None
        if function is None:
            return None
        function.argtypes = [ctypes.c_char_p, ctypes.c_void_p]
        function.restype = ctypes.c_int
        buffer = ctypes.create_string_buffer(STATFS_SIZE + 512)
        if function(os.fsencode(str(path)), buffer) != 0:
            return None
        return parse_statfs(buffer.raw)
    except (OSError, ValueError):
        return None


def read_mount_table():
    """The output of the system `mount` command, or None."""
    for candidate in ("/sbin/mount", "/bin/mount", "/usr/bin/mount"):
        if os.access(candidate, os.X_OK):
            try:
                result = subprocess.run([candidate], text=True, capture_output=True, timeout=10,
                                        env={"PATH": _SYSTEM_PATH, "LC_ALL": "C"})
            except (OSError, subprocess.SubprocessError):
                return None
            return result.stdout if result.returncode == 0 else None
    return None


def parse_mounts(text):
    """[(mount point, fs type, options)] from macOS or Linux `mount` output."""
    entries = []
    for line in text.splitlines():
        found = _MOUNT_LINE.match(line.strip())
        if not found:
            continue
        options = [item.strip() for item in found["options"].split(",")]
        fstype = found["type"] or (options[0] if options else "")
        entries.append((found["point"], fstype, frozenset(options)))
    return entries


def _device(path):
    return os.stat(path).st_dev


def mount_entries(path, mounts, device_of=_device):
    """[(fs type, options)] of the mounts holding `path`, matched by device; None when none match.

    Automounted and network mount points are never touched.
    """
    try:
        device = device_of(path)
    except OSError:
        return None
    matched = []
    for point, fstype, options in mounts:
        if fstype in _UNTOUCHED_FS:
            continue
        try:
            if device_of(point) == device:
                matched.append((fstype, options))
        except OSError:
            continue
    return matched or None


def mount_options(path, mounts, device_of=_device):
    """Union of the options of the mounts holding `path`; None when no mount matches."""
    entries = mount_entries(path, mounts, device_of)
    return None if entries is None else frozenset().union(*(options for _, options in entries))


def unreliable_fs(fstype):
    return fstype in _UNRELIABLE_FS or fstype == "fuse" or fstype.startswith(("fuse.", "fuseblk"))


def unclassified_statfs_type(fstype):
    """True when a statfs fs type name says nothing about who owns a file: network, FUSE or unknown."""
    return (not fstype or fstype in _NETWORK_FS or unreliable_fs(fstype)
            or fstype.startswith(("fuse", "macfuse", "osxfuse")))


def unclassified_statfs(flags, fstype):
    """True unless macOS statfs shows a local (MNT_LOCAL) apfs or hfs mount.

    A deny list misses new types (FSKit's `lifs`, `fskit`, `ftp`), so only the local
    Apple filesystems that store real owners are classified.
    """
    return unclassified_statfs_type(fstype) or fstype not in _OWNER_FS or not flags & MNT_LOCAL


def ownership_probe(statfs=darwin_statfs, mount_table=read_mount_table, device_of=_device):
    """Return f(path) -> True (ownership ignored), False (enforced) or None (cannot tell).

    A filesystem whose ownership is synthesized or forwarded (by the mount table), or on
    macOS any statfs result other than a local (MNT_LOCAL) apfs or hfs mount, is None
    whatever else is known. Otherwise either method reporting ownership-disabled wins, and enforcement
    needs at least one method.
    """
    cache = []

    def mounts():
        if not cache:
            text = mount_table()
            cache.append(None if text is None else parse_mounts(text))
        return cache[0]

    def ignored(path):
        found = statfs(str(path))
        table = mounts()
        entries = None if table is None else mount_entries(str(path), table, device_of)
        if entries is not None and any(unreliable_fs(fstype) for fstype, _ in entries):
            return None
        if found is not None and unclassified_statfs(found[0], found[2]):
            return None
        options = None if entries is None else frozenset().union(*(options for _, options in entries))
        if found is not None and found[0] & MNT_IGNORE_OWNERSHIP:
            return True
        if options is not None and "noowners" in options:
            return True
        if found is None and options is None:
            return None
        return False
    return ignored


def acl_grants(text):
    """True when acl_to_text(3) output has an entry that is not a plain deny entry."""
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("!#acl"):
            continue
        fields = line.rsplit(":", 2)
        if len(fields) != 3 or fields[1].split(",")[0] != "deny":
            return True
    return False


def darwin_acl_text(path, libc=None):
    """The extended ACL of `path` (not followed if a link) as text; "" when there is none."""
    libc = libc or ctypes.CDLL(None, use_errno=True)
    get, to_text, free = libc.acl_get_link_np, libc.acl_to_text, libc.acl_free
    get.argtypes, get.restype = [ctypes.c_char_p, ctypes.c_int], ctypes.c_void_p
    to_text.argtypes, to_text.restype = [ctypes.c_void_p, ctypes.c_void_p], ctypes.c_void_p
    free.argtypes, free.restype = [ctypes.c_void_p], ctypes.c_int
    handle = get(os.fsencode(str(path)), ACL_TYPE_EXTENDED)
    if not handle:
        code = ctypes.get_errno()
        if code == errno.ENOENT:  # no ACL (the path itself was just checked with lstat)
            return ""
        raise OSError(code, os.strerror(code), str(path))
    try:
        text = to_text(handle, None)
        if not text:
            raise OSError(ctypes.get_errno(), "acl_to_text failed", str(path))
        try:
            return ctypes.string_at(text).decode("utf-8", "replace")
        finally:
            free(text)
    finally:
        free(handle)


def granting_acl(path):
    """True when `path` has an ACL entry that may grant access, or its ACL cannot be read."""
    try:
        if sys.platform == "darwin":
            return acl_grants(darwin_acl_text(path))
        if sys.platform.startswith("linux"):
            try:
                os.getxattr(path, "system.posix_acl_access", follow_symlinks=False)
            except OSError as error:
                if error.errno in (errno.ENODATA, errno.ENOTSUP, errno.EOPNOTSUPP):
                    return False
                raise
            return True
        return False
    except (OSError, AttributeError):
        return True


def check_socket(path, home, uid=None, environ=None, *, lstat=os.lstat, ignores_ownership=None,
                 acl_of=granting_acl):
    """Check the socket and its real parents; return (real path, residuals). Skip if absent.

    Refuses a socket another user could have planted or can write, a socket on a
    mount that ignores ownership unless FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1, and a
    socket on a mount that cannot be classified or has unreliable ownership.
    """
    uid = os.getuid() if uid is None else uid
    trusted = trust_noowners(os.environ if environ is None else environ)
    ignored = ignores_ownership or ownership_probe()
    path = Path(path)
    try:
        own = lstat(path)
        real = Path(os.path.realpath(path, strict=True))
        found = lstat(real)
    except FileNotFoundError:
        raise Skip("engine_unreachable") from None
    except OSError:
        raise Refused("context_not_local_unix", "socket path cannot be resolved") from None
    if not stat.S_ISSOCK(own.st_mode):
        raise Refused("context_not_local_unix", "endpoint is not a socket (or is a link)")
    if (own.st_dev, own.st_ino) != (found.st_dev, found.st_ino):
        raise Refused("context_not_local_unix", "socket changed while its path was resolved")
    unenforced = []
    for entry in (real, *real.parents):
        verdict = ignored(entry)
        if verdict is not False:
            unenforced.append((entry, verdict))
            continue
        if entry == real:
            if found.st_uid != uid or found.st_mode & 0o022:
                raise Refused("context_not_local_unix", "socket owner or mode is unsafe")
        else:
            info = lstat(entry)
            sticky_root = info.st_uid == 0 and info.st_mode & stat.S_ISVTX
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid not in (uid, 0)
                    or (info.st_mode & 0o022 and not sticky_root)):
                raise Refused("context_not_local_unix", f"socket directory owner or mode is unsafe: {entry}")
        if acl_of(entry):
            raise Refused("context_not_local_unix",
                          f"socket path has an access control list that grants access: {entry}")
    if unenforced:
        where = ", ".join(f"{entry} ({'ownership ignored' if verdict else 'mount not classified'})"
                          for entry, verdict in unenforced)
        if any(verdict is None for _, verdict in unenforced):
            raise Refused("socket_ownership_unenforced",
                          f"owner and mode checks are not enforced for {where}; a mount that cannot be "
                          f"classified or has unreliable ownership is refused even with {TRUST_NOOWNERS}=1")
        if not trusted:
            raise Refused("socket_ownership_unenforced",
                          f"owner and mode checks are not enforced for {where}; set {TRUST_NOOWNERS}=1 "
                          "only on a single-user host")
        return real, (NOOWNERS_RESIDUAL,)
    return real, ()


def parse_route(returncode, stdout, stderr):
    """Fields of macOS `route -n get` output; destination None when there is no route at all."""
    if returncode != 0:
        if "not in table" in stderr:
            return {"destination": None}
        raise RuntimeError("host route lookup failed")
    fields = {}
    for line in stdout.splitlines():
        key, separator, value = line.partition(":")
        if separator:
            fields[key.strip()] = value.strip()
    if "destination" not in fields:
        raise RuntimeError("host route lookup printed no destination")
    return fields


def host_route(address):
    """Look up this host's route to `address` without sending a packet (macOS only)."""
    if sys.platform != "darwin":
        raise RuntimeError("the host route control is implemented for macOS hosts only")
    ipaddress.ip_address(address)
    result = subprocess.run(["/sbin/route", "-n", "get", address], text=True, capture_output=True,
                            timeout=10, env={"PATH": _SYSTEM_PATH, "LC_ALL": "C"})
    return parse_route(result.returncode, result.stdout, result.stderr)


# Containers that only read or seal artifacts need no capability at all.
HELPER_SECURITY = ("--cap-drop", "ALL", "--security-opt", "no-new-privileges")
ABSENT_STATUS = 3
TREE_MANIFEST = "framework-tree.sha256"
VERIFIED_MARKER = "framework-verified"
# A plain artifact (the inputs volume): every listed file must match, then the
# manifest's own digest is printed. A missing manifest exits ABSENT_STATUS.
PLAIN_CHECK = r"""set -eu
cd /artifact
test -f "$1" || exit 3
sha256sum -c --quiet "$1" >/dev/null || { echo "sha256sum -c $1 failed" >&2; exit 1; }
sha256sum < "$1" | cut -d' ' -f1
"""
# The whole-tree listing of a sealed volume: every directory, regular file (with
# its SHA-256), symlink (with its target) and any other object, each with its
# permission bits, owner and group (fix round 1, M7), sorted, without the seal
# files themselves. The two seal temporaries are left out of the listing because
# the seal writes them in place; the seal and every use require them absent.
TREE_FUNCTION = r"""if stat -c %a . >/dev/null 2>&1; then meta() { stat -c '%a %u %g' "$1"; }
else meta() { stat -f '%Mp%Lp %u %g' "$1"; }; fi
tree() {
  find . -mindepth 1 ! -path ./framework-tree.sha256 ! -path ./framework-tree.sha256.tmp \
    ! -path ./framework-verified ! -path ./framework-verified.tmp -print | LC_ALL=C sort |
  while IFS= read -r p; do
    m=$(meta "$p")
    if [ -h "$p" ]; then printf 'link %s %s -> %s\n' "$m" "$p" "$(readlink "$p")"
    elif [ -f "$p" ]; then printf 'file %s %s %s\n' "$(sha256sum < "$p" | cut -d' ' -f1)" "$m" "$p"
    elif [ -d "$p" ]; then printf 'dir %s %s\n' "$m" "$p"
    else printf 'other %s %s\n' "$m" "$p"; fi
  done
}
no_seal_temporaries() {
  for t in framework-tree.sha256.tmp framework-verified.tmp; do
    if [ -e "$t" ] || [ -h "$t" ]; then fail "leftover seal temporary $t"; fi
  done
}
"""
# Bumped whenever TREE_FUNCTION changes; build recipes include it, so a volume
# sealed in another format is never mistaken for a current one.
TREE_FORMAT = 2
# Written by the build driver only after its read-only checks passed. The marker
# is the last write and names the tree manifest's digest.
SEAL_BODY = r"""set -eu
fail() { echo "$*" >&2; exit 1; }
cd "$STAGE"
test ! -e framework-verified || fail "already sealed"
test ! -e framework-tree.sha256 || fail "already sealed"
no_seal_temporaries
tree > framework-tree.sha256.tmp
mv framework-tree.sha256.tmp framework-tree.sha256
chmod 0444 framework-tree.sha256
digest=$(sha256sum < framework-tree.sha256 | cut -d' ' -f1)
printf 'verified %s\n' "$digest" > framework-verified.tmp
chmod 0444 framework-verified.tmp
mv framework-verified.tmp framework-verified
echo "sealed $digest"
"""
# Run read-only at every use: the marker must exist and name the manifest, and the
# tree must still equal the manifest. Prints the manifest digest last.
SEALED_CHECK_BODY = r"""set -eu
fail() { echo "$*" >&2; exit 1; }
cd "$STAGE"
test -f framework-verified || fail "no framework-verified marker"
test -f framework-tree.sha256 || fail "no framework-tree.sha256"
no_seal_temporaries
digest=$(sha256sum < framework-tree.sha256 | cut -d' ' -f1)
test "$(cat framework-verified)" = "verified $digest" || fail "framework-verified does not name framework-tree.sha256"
tree | cmp -s - framework-tree.sha256 || fail "the tree differs from framework-tree.sha256"
echo "$digest"
"""


def stage_prefix(stage):
    if not re.fullmatch(r"/[A-Za-z0-9_./-]+", stage) or ".." in stage.split("/"):
        raise ValueError(f"unexpected stage path {stage!r}")
    return f"STAGE='{stage}'\n"


def seal_script(stage):
    return stage_prefix(stage) + TREE_FUNCTION + SEAL_BODY


def sealed_check_script(stage):
    return stage_prefix(stage) + TREE_FUNCTION + SEALED_CHECK_BODY


class Engine:
    def __init__(self, docker, endpoint, env, context, residuals=()):
        self.docker = docker
        self.endpoint = endpoint
        self.env = env
        self.context = context
        self.residuals = tuple(residuals)

    @property
    def target(self):
        return ["--host", self.endpoint]

    def run(self, *argv, check=True, timeout=45, data=None, binary=False):
        result = subprocess.run([self.docker, *self.target, *map(str, argv)], input=data, text=not binary,
                                capture_output=True, timeout=timeout, env=self.env)
        if check and result.returncode:
            raise RuntimeError(f"docker {argv[0]} {argv[1] if len(argv) > 1 else ''} failed "
                               f"with exit {result.returncode}")
        return result

    def output(self, *argv, **kw):
        return self.run(*argv, **kw).stdout

    def inspect(self, kind, *names):
        return json.loads(self.output(kind, "inspect", *names))

    def server_major(self):
        version = self.run("version", "--format", "{{.Server.Version}}", check=False, timeout=20)
        found = re.match(r"(\d+)\.", version.stdout.strip()) if version.returncode == 0 else None
        if not found:
            raise Skip("engine_unreachable")
        return int(found.group(1))

    def image(self, image_id, os_name="linux", arch="arm64"):
        if not _IMAGE_ID.fullmatch(image_id or ""):
            raise Refused("image_id_mismatch", "images are named only by exact sha256 ID")
        found = self.run("image", "inspect", image_id, check=False)
        if found.returncode:
            raise Skip(f"image_absent:{image_id}")
        entry = json.loads(found.stdout)[0]
        if (entry.get("Id"), entry.get("Os"), entry.get("Architecture")) != (image_id, os_name, arch):
            raise Refused(f"image_id_mismatch:{image_id}")
        return entry

    def artifact(self, image_id, name, volume, manifest, sha256, sealed=False):
        """Check an artifact volume inside an offline, labelled, read-only container.

        Every use re-checks the contents, not only the manifest: a plain volume runs
        `sha256sum -c` over its manifest, and a sealed volume (a build output) must
        carry the `framework-verified` marker written only after its build checks
        passed, and its whole tree must equal `framework-tree.sha256`. The pinned
        `sha256` is the manifest's digest in both cases.
        """
        if self.run("volume", "inspect", volume, check=False).returncode:
            raise Skip(f"artifacts_absent:{name}")
        key, token = new_label()
        script = sealed_check_script("/artifact") if sealed else PLAIN_CHECK
        result = self.run("run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                          "--label", f"{key}={token}", *HELPER_SECURITY,
                          "--mount", f"type=volume,src={volume},dst=/artifact,readonly",
                          "--entrypoint", "/bin/sh", image_id, "-c", script, "check", manifest,
                          check=False, timeout=600)
        if result.returncode == ABSENT_STATUS:
            raise Skip(f"artifacts_absent:{name}")
        lines = result.stdout.split()
        if result.returncode or not lines:
            raise Refused(f"artifact_digest_mismatch:{name}", (result.stderr or "").strip()[-300:])
        if lines[-1] != sha256:
            raise Refused(f"artifact_digest_mismatch:{name}")

    def subnet_free(self, subnet=FIXTURE_SUBNET):
        wanted = ipaddress.ip_network(subnet)
        ids = self.output("network", "ls", "--no-trunc", "--format", "{{.ID}}").split()
        for entry in (self.inspect("network", *ids) if ids else []):
            for config in (entry.get("IPAM") or {}).get("Config") or []:
                if config.get("Subnet") and ipaddress.ip_network(config["Subnet"], strict=False).overlaps(wanted):
                    raise Skip("subnet_in_use")

    def resources(self, min_memory, min_cpus):
        info = json.loads(self.output("info", "--format", "{{json .}}"))
        if int(info.get("MemTotal", 0)) < min_memory or int(info.get("NCPU", 0)) < min_cpus:
            raise Skip("engine_resources")

    def inventory(self):
        """Read-only listing of every container, network and volume on the engine."""
        def names(*argv):
            return sorted(self.output(*argv).split())
        containers = names("ps", "-a", "--no-trunc", "--format", "{{.ID}}")
        networks = names("network", "ls", "--no-trunc", "--format", "{{.ID}}")
        volumes = names("volume", "ls", "--format", "{{.Name}}")
        return {
            "containers": sorted((c["Id"], c["Name"], c["State"]["Status"])
                                 for c in (self.inspect("container", *containers) if containers else [])),
            "networks": sorted((n["Id"], n["Name"]) for n in (self.inspect("network", *networks) if networks else [])),
            "volumes": volumes,
        }

    def cleanup(self, key, token):
        """Remove only objects whose label `key` equals `token`, re-checked by inspection.

        An object that disappears between listing, inspection and removal is already gone.
        """
        if not _LABEL_KEY.fullmatch(key or "") or not _TOKEN.fullmatch(token or ""):
            raise ValueError("cleanup needs a fixture label key and a random hex token")
        selector = f"label={key}={token}"

        def gone(result, name):
            return result.returncode != 0 and missing_object(result.stderr, name)

        def owned(kind, listing, labels_of):
            names = []
            for name in self.output(*listing, "--filter", selector).split():
                found = self.run(kind, "inspect", name, check=False)
                if gone(found, name):
                    continue
                if found.returncode:
                    raise RuntimeError(f"docker {kind} inspect failed with exit {found.returncode}")
                if (labels_of(json.loads(found.stdout)[0]) or {}).get(key) == token:
                    names.append(name)
            return names

        def remove(kind, names, *flags):
            removed = []
            for name in names:
                result = self.run(kind, "rm", *flags, name, check=False, timeout=90)
                if result.returncode == 0:
                    removed.append(name)
                elif not gone(result, name):
                    raise RuntimeError(f"docker {kind} rm failed with exit {result.returncode}")
            return removed

        removed = {}
        removed["containers"] = remove("container", owned(
            "container", ("ps", "-a", "--no-trunc", "--format", "{{.ID}}"), lambda e: e["Config"].get("Labels")),
            "--force", "--volumes")
        removed["networks"] = remove("network", owned(
            "network", ("network", "ls", "--no-trunc", "--format", "{{.ID}}"), lambda e: e.get("Labels")))
        removed["volumes"] = remove("volume", owned(
            "volume", ("volume", "ls", "--format", "{{.Name}}"), lambda e: e.get("Labels")))
        return removed


def missing_object(stderr, name):
    """True when docker's error says exactly that `name` does not exist (Docker 29 wording)."""
    named = re.escape(name)
    pattern = (rf"^Error(?:: | response from daemon: )(?:No such (?:container|network|volume|object): {named}"
               rf"|network {named} not found|get {named}: no such volume)$")
    return any(re.fullmatch(pattern, line) for line in (stderr or "").splitlines())


def new_label():
    return LABEL_KEY, secrets.token_hex(16)


def connect(context=None, environ=None, uid=None):
    """Resolve, check and pin the engine socket. Raises Skip or Refused."""
    environ = dict(os.environ if environ is None else environ)
    trust_noowners(environ)
    env = scrubbed_env(environ)
    name = resolve_context(context, environ)
    if not _CONTEXT_NAME.fullmatch(name):
        raise Refused("context_not_local_unix", "context name is not a plain name")
    docker = shutil.which("docker", path=env.get("PATH", ""))
    if docker is None:
        raise Skip("engine_cli_absent")
    home = Path(env.get("HOME") or Path.home())
    found = subprocess.run([docker, "context", "inspect", name], text=True, capture_output=True,
                           timeout=20, env=env)
    if found.returncode:
        raise Skip("context_absent")
    try:
        endpoint = json.loads(found.stdout)[0]["Endpoints"]["docker"]["Host"]
    except (ValueError, LookupError, TypeError):
        raise Refused("context_not_local_unix", "context has no docker endpoint") from None
    path = allowed_socket(endpoint, home)
    real, residuals = check_socket(path, home, uid, environ)
    return Engine(docker, f"unix://{real}", env, name, residuals)


def mode(environ):
    value = environ.get("FRAMEWORK_CONTAINER_HOSTS", "")
    if value not in ("", "required"):
        raise Refused("invalid_mode")
    return value
