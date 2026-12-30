"""Offline checks for engine.py and preflight.py with a fake docker on PATH.

No container engine is contacted. Every case builds a private HOME holding a
real Unix socket (bound, never listening) at an allowlisted path, and a fake
`docker` that answers from a JSON scenario and logs each invocation.
"""
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import socket
import stat
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import engine  # noqa: E402

IMAGE = "sha256:" + "ab" * 32
OTHER = "sha256:" + "cd" * 32
GOOD_DIGEST = "11" * 32
FAILURES = []


def check(condition, description):
    if not condition:
        FAILURES.append(description)
        print(f"FAIL {description}")
    else:
        print(f"ok   {description}")


class World:
    """A private HOME, socket, fake docker and scenario."""
    roots = []

    def __init__(self, **scenario):
        # Unix socket paths are short (104 bytes on macOS); build's TMPDIR can be longer.
        self.root = Path(tempfile.mkdtemp(prefix="fwpc-", dir="/tmp" if os.path.isdir("/tmp") else None))
        World.roots.append(self.root)
        self.home = self.root / "h"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "docker.log"
        self.sock = self.make_socket(self.home / ".colima/default/docker.sock")
        wrapper = self.bin / "docker"
        wrapper.write_text(f'#!/bin/sh\nexec "{sys.executable}" -B "{HERE / "fake_docker.py"}" "$@"\n')
        wrapper.chmod(0o755)
        base = {
            "contexts": {"colima": f"unix://{self.sock}"},
            "server_version": "29.5.2",
            "images": {IMAGE: {"Id": IMAGE, "Os": "linux", "Architecture": "arm64"}},
            "networks": [{"Id": "n-user", "Name": "crawler_default", "Labels": {},
                          "Subnets": ["172.18.0.0/16"]}],
            "containers": [{"Id": "c-user", "Names": "crawler-db-1", "Labels": {}}],
            "volumes": [{"Name": "crawler_data", "Labels": {}}],
            "info": {"MemTotal": 6 << 30, "NCPU": 4},
        }
        base.update(scenario)
        self.scenario = self.root / "scenario.json"
        self.scenario.write_text(json.dumps(base))

    @staticmethod
    def make_socket(path, mode=0o600):
        path.parent.mkdir(parents=True, exist_ok=True)
        for directory in (path.parent, path.parent.parent):
            directory.chmod(0o700)
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(str(path))
        listener.close()
        path.chmod(mode)
        return path

    def env(self, **extra):
        env = {"HOME": str(self.home), "PATH": str(self.bin),
               "FAKE_DOCKER_SCENARIO": str(self.scenario), "FAKE_DOCKER_LOG": str(self.log)}
        env.update(extra)
        return env

    def preflight(self, *argv, **extra):
        result = subprocess.run([sys.executable, "-B", str(HERE / "preflight.py"), *argv],
                                env=self.env(**extra), text=True, capture_output=True, timeout=60)
        lines = result.stdout.strip().splitlines()
        return result.returncode, (lines[-1] if lines else ""), result

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


def expect_skip(description, code, argv=(), world=None, **scenario):
    world = world or World(**scenario)
    try:
        status, last, _ = world.preflight(*argv)
        check(status == 0 and last == f"SKIPPED container-hosts: {code}",
              f"skip {description}: default exit 0 with reason ({status}, {last!r})")
        status, last, _ = world.preflight(*argv, FRAMEWORK_CONTAINER_HOSTS="required")
        check(status == 1 and last == f"SKIPPED container-hosts: {code}",
              f"skip {description}: required mode exits 1 ({status}, {last!r})")
    finally:
        world.close()


def expect_failure(description, code, argv=(), world=None, **scenario):
    world = world or World(**scenario)
    try:
        for mode in ({}, {"FRAMEWORK_CONTAINER_HOSTS": "required"}):
            status, last, _ = world.preflight(*argv, **mode)
            check(status == 1 and last == f"FAILED container-hosts: {code}",
                  f"failure {description} {sorted(mode) or ['default']}: exit 1 ({status}, {last!r})")
    finally:
        world.close()


def skip_codes():
    world = World()
    world.bin.joinpath("docker").unlink()
    check(world.env()["PATH"] == str(world.bin), "offline probes cannot fall through to host tools")
    expect_skip("no docker CLI", "engine_cli_absent", world=world)
    expect_skip("context missing", "context_absent", contexts={})
    world = World()
    world.sock.unlink()
    expect_skip("socket missing", "engine_unreachable", world=world)
    expect_skip("daemon not answering", "engine_unreachable", server_version=None)
    expect_skip("engine 27", "engine_too_old", server_version="27.5.1")
    expect_skip("image absent", f"image_absent:{OTHER}", argv=("--image", OTHER))
    world = World(volumes=[])
    manifest = world.root / "artifacts.json"
    manifest.write_text(json.dumps([{"name": "native", "volume": "fw-pq-native-x",
                                     "manifest": "native-artifacts.sha256", "sha256": GOOD_DIGEST}]))
    expect_skip("artifact volume absent", "artifacts_absent:native",
                argv=("--image", IMAGE, "--artifacts", str(manifest)), world=world)
    expect_skip("fixture subnet overlaps", "subnet_in_use",
                networks=[{"Id": "n-x", "Name": "other", "Labels": {}, "Subnets": ["172.30.0.0/16"]}])
    expect_skip("too little memory", "engine_resources", info={"MemTotal": 256 << 20, "NCPU": 4})
    expect_skip("too few CPUs", "engine_resources", argv=("--min-cpus", "8"))
    check(set(engine.SKIP_CODES) == {"engine_cli_absent", "context_absent", "engine_unreachable",
                                     "engine_too_old", "image_absent", "artifacts_absent", "subnet_in_use",
                                     "engine_resources"}, "closed skip code set")


def failures():
    for endpoint in ("tcp://127.0.0.1:2375", "ssh://user@example.invalid", "npipe:////./pipe/docker_engine",
                     "unix:///var/run/docker.sock", "unix://{home}/.colima/../x/docker.sock",
                     "unix://{home}/.colima/default/other.sock", "unix://relative/docker.sock",
                     "fd://3"):
        world = World()
        world.scenario.write_text(world.scenario.read_text().replace(
            f'"unix://{world.sock}"', json.dumps(endpoint.format(home=world.home))))
        expect_failure(f"endpoint {endpoint}", "context_not_local_unix", world=world)
    for mode, description in ((0o620, "group-writable"), (0o602, "world-writable")):
        world = World()
        world.sock.chmod(mode)
        expect_failure(f"{description} socket", "context_not_local_unix", world=world)
    world = World()
    world.sock.unlink()
    world.sock.write_text("")
    world.sock.chmod(0o600)
    expect_failure("regular file instead of socket", "context_not_local_unix", world=world)
    world = World()
    real = World.make_socket(world.root / "elsewhere/docker.sock")
    world.sock.unlink()
    world.sock.symlink_to(real)
    expect_failure("symlinked socket", "context_not_local_unix", world=world)
    world = World()
    world.sock.parent.chmod(0o770)
    expect_failure("group-writable socket directory", "context_not_local_unix", world=world)
    expect_failure("context name is an option", "context_not_local_unix", argv=("--context=--host=tcp://x",))
    expect_failure("image id mismatch", f"image_id_mismatch:{IMAGE}", argv=("--image", IMAGE),
                   images={IMAGE: {"Id": OTHER, "Os": "linux", "Architecture": "arm64"}})
    expect_failure("image platform mismatch", f"image_id_mismatch:{IMAGE}", argv=("--image", IMAGE),
                   images={IMAGE: {"Id": IMAGE, "Os": "linux", "Architecture": "amd64"}})
    world = World(volumes=[{"Name": "fw-pq-native-x", "Labels": {}}],
                  artifact_sha256={"fw-pq-native-x": "22" * 32})
    manifest = world.root / "artifacts.json"
    manifest.write_text(json.dumps([{"name": "native", "volume": "fw-pq-native-x",
                                     "manifest": "native-artifacts.sha256", "sha256": GOOD_DIGEST}]))
    expect_failure("artifact digest mismatch", "artifact_digest_mismatch:native",
                   argv=("--image", IMAGE, "--artifacts", str(manifest)), world=world)
    # Task 3 review: a sealed build output whose marker or tree check fails is a
    # failure, never a skip; a plain volume whose manifest is gone is absent.
    world = World(volumes=[{"Name": "fw-pq-native-x", "Labels": {}}],
                  artifact_sha256={"fw-pq-native-x": GOOD_DIGEST}, artifact_check_fails=["fw-pq-native-x"])
    manifest = world.root / "artifacts.json"
    manifest.write_text(json.dumps([{"name": "native", "volume": "fw-pq-native-x", "sealed": True,
                                     "manifest": "framework-tree.sha256", "sha256": GOOD_DIGEST}]))
    expect_failure("sealed artifact tree check fails", "artifact_digest_mismatch:native",
                   argv=("--image", IMAGE, "--artifacts", str(manifest)), world=world)
    world = World(volumes=[{"Name": "fw-pq-inputs-x", "Labels": {}}])
    manifest = world.root / "artifacts.json"
    manifest.write_text(json.dumps([{"name": "inputs", "volume": "fw-pq-inputs-x",
                                     "manifest": "inputs.sha256", "sha256": GOOD_DIGEST}]))
    expect_skip("artifact manifest absent", "artifacts_absent:inputs",
                argv=("--image", IMAGE, "--artifacts", str(manifest)), world=world)
    world = World()
    try:
        status, last, _ = world.preflight(FRAMEWORK_CONTAINER_HOSTS="requried")
        check(status == 1 and last == "FAILED container-hosts: invalid_mode", f"unknown mode refused ({last!r})")
    finally:
        world.close()

    owner_isolation()
    chain_modes()
    real_chain()
    socket_identity()
    access_lists()


def refusal(call):
    """Run `call`; return the Refused it raised, or None."""
    try:
        call()
    except engine.Refused as refused:
        return refused
    return None


def enforced(_path):
    return False


def faked_lstat(target, **changes):
    """os.lstat, except that `target` reports the given fields (another owner cannot be made unprivileged)."""
    target = os.path.realpath(target)

    def lstat(path):
        found = os.lstat(path)
        if os.path.realpath(path) != target or os.path.islink(path):
            return found
        fields = list(found)
        for name, value in changes.items():
            fields[("st_mode", "st_ino", "st_dev", "st_nlink", "st_uid").index(name)] = value
        return os.stat_result(fields)
    return lstat


def owner_isolation():
    # Each case changes only one field of one entry; the unchanged control passes, so a refusal
    # can only come from the check under test.
    world = World()
    try:
        uid = os.getuid()
        control = refusal(lambda: engine.check_socket(world.sock, world.home, uid=uid, environ={},
                                                      lstat=faked_lstat(world.sock), ignores_ownership=enforced))
        check(control is None, f"owner control: unchanged socket and chain accepted ({control})")
        found = refusal(lambda: engine.check_socket(world.sock, world.home, uid=uid, environ={},
                                                    lstat=faked_lstat(world.sock, st_uid=uid + 1),
                                                    ignores_ownership=enforced))
        check(found is not None and found.reason == "context_not_local_unix"
              and found.detail == "socket owner or mode is unsafe",
              f"socket owned by another user refused by the socket owner check ({found})")
        found = refusal(lambda: engine.check_socket(world.sock, world.home, uid=uid, environ={},
                                                    lstat=faked_lstat(world.sock.parent, st_uid=uid + 1),
                                                    ignores_ownership=enforced))
        check(found is not None and found.reason == "context_not_local_unix"
              and found.detail.startswith("socket directory owner or mode is unsafe"),
              f"socket directory owned by another user refused ({found})")
        found = refusal(lambda: engine.check_socket(world.sock, world.home, uid=uid, environ={},
                                                    lstat=faked_lstat(world.sock.parent, st_uid=0),
                                                    ignores_ownership=enforced))
        check(found is None, f"root-owned socket directory accepted ({found})")
    finally:
        world.close()


def chain_modes():
    # One field of the socket's directory changes per case; the unchanged control passes in owner_isolation.
    world = World()
    try:
        uid = os.getuid()
        parent = world.sock.parent

        def outcome(**changes):
            return refusal(lambda: engine.check_socket(world.sock, world.home, uid=uid, environ={},
                                                       lstat=faked_lstat(parent, **changes),
                                                       ignores_ownership=enforced))

        def unsafe(found):
            return (found is not None and found.reason == "context_not_local_unix"
                    and found.detail == f"socket directory owner or mode is unsafe: {os.path.realpath(parent)}")
        directory = stat.S_IFDIR
        found = outcome(st_mode=directory | 0o1777)
        check(unsafe(found), f"caller-owned sticky world-writable directory refused (sticky is root-only) ({found})")
        found = outcome(st_uid=uid + 1, st_mode=directory | 0o1777)
        check(unsafe(found), f"sticky world-writable directory of another user refused ({found})")
        found = outcome(st_uid=0, st_mode=directory | 0o1777)
        check(found is None, f"root-owned sticky world-writable directory accepted ({found})")
        found = outcome(st_uid=0, st_mode=directory | 0o777)
        check(unsafe(found), f"root-owned world-writable directory without sticky bit refused ({found})")
        found = outcome(st_uid=0, st_mode=directory | 0o775)
        check(unsafe(found), f"root-owned group-writable directory without sticky bit refused ({found})")
        found = outcome(st_mode=stat.S_IFREG | 0o700)
        check(unsafe(found), f"a parent that is not a directory refused ({found})")
    finally:
        world.close()


def socket_identity():
    # The lexical socket and its real path must be the same file: fake only the real path's inode.
    world = World()
    try:
        shutil.rmtree(world.home / ".colima")
        safe = world.root / "safe"
        safe.mkdir(mode=0o700)
        real = Path(os.path.realpath(World.make_socket(safe / "colima/default/docker.sock")))
        (world.home / ".colima").symlink_to(safe / "colima")

        def swapped(path):
            found = os.lstat(path)
            if str(path) != str(real):
                return found
            fields = list(found)
            fields[1] = found.st_ino + 1
            return os.stat_result(fields)
        control = refusal(lambda: engine.check_socket(world.sock, world.home, environ={},
                                                      ignores_ownership=enforced))
        check(control is None, f"identity control: linked socket with a safe chain accepted ({control})")
        found = refusal(lambda: engine.check_socket(world.sock, world.home, environ={}, lstat=swapped,
                                                    ignores_ownership=enforced))
        check(found is not None and found.reason == "context_not_local_unix"
              and found.detail == "socket changed while its path was resolved",
              f"a different file at the real path is refused ({found})")
    finally:
        world.close()


def access_lists():
    # Mode bits say nothing about an ACL entry that grants access, so any allow entry is refused.
    check(engine.acl_grants("") is False, "ACL text: no ACL grants nothing")
    deny = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n"
    check(engine.acl_grants(deny) is False, "ACL text: deny-only entries grant nothing")
    allow = deny + ("group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:"
                    "allow,file_inherit,directory_inherit:write,delete_child\n")
    check(engine.acl_grants(allow) is True, "ACL text: an allow entry grants access")
    check(engine.acl_grants("!#acl 1\nsomething odd\n") is True, "ACL text: an unreadable entry is refused")
    # The entry type is the whole first tag of the second-to-last field, and only "deny".
    for odd in ("group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:denyx:delete",
                "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow,deny:delete",
                "!bogus 1"):
        check(engine.acl_grants(f"!#acl 1\n{odd}\n") is True, f"ACL text: {odd!r} is refused")
    acl_readers()
    # An ACL that cannot be read is treated as one that grants access.
    import errno
    saved = engine.darwin_acl_text, getattr(os, "getxattr", None)

    def unreadable(*_args, **_kw):
        raise OSError(errno.EACCES, "permission denied")
    engine.darwin_acl_text = unreadable
    os.getxattr = unreadable
    try:
        verdict = engine.granting_acl("/")
    finally:
        engine.darwin_acl_text = saved[0]
        if saved[1] is None:
            del os.getxattr
        else:
            os.getxattr = saved[1]
    check(verdict is True or not sys.platform.startswith(("darwin", "linux")),
          f"an ACL that cannot be read is refused ({verdict})")
    world = World()
    try:
        parent = Path(os.path.realpath(world.sock.parent))
        found = refusal(lambda: engine.check_socket(world.sock, world.home, environ={}, ignores_ownership=enforced,
                                                    acl_of=lambda path: Path(path) == parent))
        check(found is not None and found.reason == "context_not_local_unix"
              and found.detail == f"socket path has an access control list that grants access: {parent}",
              f"an ACL on a real parent is refused ({found})")
        found = refusal(lambda: engine.check_socket(world.sock, world.home, environ={}, ignores_ownership=enforced,
                                                    acl_of=lambda path: Path(path) == parent.parent.parent))
        check(found is not None and found.detail.startswith("socket path has an access control list"),
              f"an ACL higher in the real chain is refused ({found})")
        found = refusal(lambda: engine.check_socket(world.sock, world.home, environ={}, ignores_ownership=enforced,
                                                    acl_of=lambda path: Path(path) == Path(os.path.realpath(world.sock))))
        check(found is not None and found.detail.startswith("socket path has an access control list"),
              f"an ACL on the socket itself is refused ({found})")
        if sys.platform == "darwin":
            # Live: the real ACL reader on this host, through preflight.
            subprocess.run(["/bin/chmod", "+a", "everyone deny delete", str(parent)], check=True)
            status, last, _ = world.preflight()
            check(status == 0 and last == "READY", f"live: a deny-only ACL is accepted ({status}, {last!r})")
            subprocess.run(["/bin/chmod", "+a", "everyone allow add_file", str(parent)], check=True)
            status, last, result = world.preflight()
            check(status == 1 and last == "FAILED container-hosts: context_not_local_unix"
                  and "access control list" in result.stderr,
                  f"live: an allow ACL on the socket directory is refused ({status}, {last!r})")
    finally:
        if sys.platform == "darwin":
            subprocess.run(["/bin/chmod", "-N", str(world.sock.parent)], check=False)
        world.close()


class FakeLibc:
    """acl_get_link_np, acl_to_text and acl_free answering from Python; errno through ctypes.set_errno."""

    def __init__(self, get, to_text):
        self.freed = []
        self.acl_get_link_np = FakeFunction(get)
        self.acl_to_text = FakeFunction(to_text)
        self.acl_free = FakeFunction(lambda pointer: self.freed.append(pointer) or 0)


class FakeFunction:
    def __init__(self, behaviour):
        self.behaviour = behaviour

    def __call__(self, *args):
        return self.behaviour(*args)


def acl_readers():
    # The real readers' error branches, with the C library and the platform faked.
    import ctypes
    import errno
    import types
    handle = 0x5EED

    def null(code):
        def call(*_args):
            ctypes.set_errno(code)
            return None
        return call
    deny = ctypes.create_string_buffer(b"!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n")
    allow = ctypes.create_string_buffer(b"!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n")
    saved = engine.sys, engine.darwin_acl_text, getattr(os, "getxattr", None)
    real_reader = engine.darwin_acl_text

    def darwin(libc):
        engine.sys = types.SimpleNamespace(platform="darwin")
        engine.darwin_acl_text = lambda path: real_reader(path, libc=libc)
        try:
            return engine.granting_acl("/x")
        finally:
            engine.sys, engine.darwin_acl_text = saved[0], saved[1]
    verdict = darwin(FakeLibc(null(errno.ENOENT), null(errno.EINVAL)))
    check(verdict is False, f"macOS reader: acl_get_link_np NULL with ENOENT is no ACL ({verdict})")
    verdict = darwin(FakeLibc(null(errno.EACCES), null(errno.EINVAL)))
    check(verdict is True, f"macOS reader: acl_get_link_np NULL with EACCES is refused ({verdict})")
    libc = FakeLibc(lambda *_args: handle, null(errno.ENOMEM))
    verdict = darwin(libc)
    check(verdict is True and libc.freed == [handle],
          f"macOS reader: acl_to_text NULL is refused and the ACL freed ({verdict}, {libc.freed})")
    libc = FakeLibc(lambda *_args: handle, lambda *_args: ctypes.addressof(deny))
    verdict = darwin(libc)
    check(verdict is False and libc.freed == [ctypes.addressof(deny), handle],
          f"macOS reader: a deny-only text is accepted and both are freed ({verdict}, {libc.freed})")
    verdict = darwin(FakeLibc(lambda *_args: handle, lambda *_args: ctypes.addressof(allow)))
    check(verdict is True, f"macOS reader: an allow text is refused ({verdict})")

    def linux(answer):
        seen = []

        def getxattr(path, name, follow_symlinks=True):
            seen.append((name, follow_symlinks))
            if isinstance(answer, int):
                raise OSError(answer, os.strerror(answer))
            return answer
        engine.sys = types.SimpleNamespace(platform="linux")
        os.getxattr = getxattr
        try:
            return engine.granting_acl("/x"), seen
        finally:
            engine.sys = saved[0]
            if saved[2] is None:
                del os.getxattr
            else:
                os.getxattr = saved[2]
    for answer, expected, description in ((errno.ENODATA, False, "ENODATA is no ACL"),
                                          (errno.ENOTSUP, False, "ENOTSUP is no ACL"),
                                          (errno.EACCES, True, "EACCES is refused"),
                                          (b"\x02\x00\x00\x00", True, "an access ACL is refused")):
        verdict, seen = linux(answer)
        check(verdict is expected and seen == [("system.posix_acl_access", False)],
              f"Linux reader: {description} ({verdict}, {seen})")


def real_chain():
    # ~/.colima is a link; its real parent is writable by everyone (and not sticky).
    world = World()
    try:
        shutil.rmtree(world.home / ".colima")
        exposed = world.root / "exposed"
        real = World.make_socket(exposed / "colima/default/docker.sock")
        exposed.chmod(0o777)
        (world.home / ".colima").symlink_to(exposed / "colima")
        expect_failure("world-writable real parent behind a linked directory", "context_not_local_unix",
                       world=world)
    finally:
        shutil.rmtree(world.root, ignore_errors=True)
    # A linked directory with a safe real chain is accepted and calls name the real socket.
    world = World()
    try:
        shutil.rmtree(world.home / ".colima")
        safe = world.root / "safe"
        safe.mkdir(mode=0o700)
        real = World.make_socket(safe / "colima/default/docker.sock")
        (world.home / ".colima").symlink_to(safe / "colima")
        status, last, _ = world.preflight()
        check(status == 0 and last == "READY", f"linked directory with a safe real chain ({status}, {last!r})")
        hosts = {call["argv"][1] for call in world.calls() if call["argv"][:1] == ["--host"]}
        check(hosts == {f"unix://{os.path.realpath(real)}"}, f"calls are pinned to the real socket path ({hosts})")
    finally:
        world.close()


def noowners():
    world = World()
    try:
        ignored = lambda path: Path(path) == Path(os.path.realpath(world.sock)).parent.parent  # noqa: E731
        found = refusal(lambda: engine.check_socket(world.sock, world.home, environ={},
                                                    ignores_ownership=ignored))
        check(found is not None and found.reason == "socket_ownership_unenforced",
              f"socket on an ownership-disabled mount refused by default ({found})")
        unknown = lambda path: None  # noqa: E731
        found = refusal(lambda: engine.check_socket(world.sock, world.home, environ={},
                                                    ignores_ownership=unknown))
        check(found is not None and found.reason == "socket_ownership_unenforced",
              f"undetermined ownership enforcement refused ({found})")
        for trust in ({}, {engine.TRUST_NOOWNERS: "1"}):
            for verdict in (unknown, lambda path: None if Path(path) == Path(os.path.realpath(world.sock)).parent
                            else ignored(path)):
                found = refusal(lambda: engine.check_socket(world.sock, world.home, environ=trust,
                                                            ignores_ownership=verdict))
                check(found is not None and found.reason == "socket_ownership_unenforced"
                      and "mount not classified" in found.detail,
                      f"an unclassified mount is refused even with {sorted(trust) or ['no trust']} ({found})")
        real, residuals = engine.check_socket(world.sock, world.home, environ={engine.TRUST_NOOWNERS: ""},
                                              ignores_ownership=enforced)
        check(residuals == (), f"an empty {engine.TRUST_NOOWNERS} is the same as unset ({residuals})")
        for value in ("0", "true", "yes", " 1", "1 ", "01"):
            found = refusal(lambda: engine.check_socket(world.sock, world.home,
                                                        environ={engine.TRUST_NOOWNERS: value},
                                                        ignores_ownership=ignored))
            check(found is not None and found.reason == "invalid_trust_noowners",
                  f"{engine.TRUST_NOOWNERS}={value!r} is invalid ({found})")
        real, residuals = engine.check_socket(world.sock, world.home, environ={engine.TRUST_NOOWNERS: "1"},
                                              ignores_ownership=ignored)
        check(residuals == ("noowners-socket",) and real == Path(os.path.realpath(world.sock)),
              f"{engine.TRUST_NOOWNERS}=1 accepts with the residual ({residuals})")
        real, residuals = engine.check_socket(world.sock, world.home, environ={engine.TRUST_NOOWNERS: "1"},
                                              ignores_ownership=enforced)
        check(residuals == (), "no residual where ownership is enforced")
        # Through preflight: closed failure in every mode, and the residual on the READY line.
        saved = engine.ownership_probe
        engine.ownership_probe = lambda: ignored
        try:
            for extra in ({}, {"FRAMEWORK_CONTAINER_HOSTS": "required"}):
                status, out = in_process(world, **extra)
                check(status == 1 and out[-1:] == ["FAILED container-hosts: socket_ownership_unenforced"],
                      f"preflight refuses an ownership-disabled socket {sorted(extra) or ['default']} ({out[-1:]})")
            status, out = in_process(world, **{engine.TRUST_NOOWNERS: "1"})
            check(status == 0 and out[-1:] == ["READY residual=noowners-socket"],
                  f"preflight READY line states the residual ({status}, {out[-1:]})")
            status, out = in_process(world, **{engine.TRUST_NOOWNERS: "yes"})
            check(status == 1 and out[-1:] == ["FAILED container-hosts: invalid_trust_noowners"],
                  f"preflight refuses an invalid trust value ({out[-1:]})")
        finally:
            engine.ownership_probe = saved
    finally:
        world.close()
    check({"socket_ownership_unenforced", "invalid_trust_noowners"} <= set(engine.FAIL_CODES),
          "ownership failure codes are closed failure codes")


def in_process(world, **extra):
    import preflight
    buffer = io.StringIO()
    with contextlib.redirect_stdout(buffer), contextlib.redirect_stderr(io.StringIO()):
        status = preflight.guarded(lambda found: preflight.report("READY", False, residuals=found.residuals),
                                   environ=world.env(**extra))
    return status, buffer.getvalue().strip().splitlines()


def statfs_buffer(flags, mount_point, fstype="apfs"):
    # Offsets of the macOS SDK struct statfs (64-bit inodes), from offsetof: f_flags 64,
    # f_fstypename 72 (16 bytes), f_mntonname 88.
    import struct
    data = bytearray(2168)
    struct.pack_into("=I", data, 64, flags)
    name = mount_point.encode()
    data[88:88 + len(name)] = name
    kind = fstype.encode()
    data[72:72 + len(kind)] = kind
    return bytes(data)


MOUNTS_DARWIN = """/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)
devfs on /dev (devfs, local, nobrowse)
/dev/disk3s5 on /System/Volumes/Data (apfs, local, journaled, nobrowse, protect, root data)
map auto_home on /System/Volumes/Data/home (autofs, automounted, nobrowse)
/dev/disk9s1 on /Volumes/Example Disk (apfs, local, nodev, nosuid, journaled, noowners)
"""
MOUNTS_LINUX = """/dev/sda1 on / type ext4 (rw,relatime)
/dev/sdb1 on /media/stick type vfat (rw,noowners,uid=1000)
"""


def detection():
    flags, point, fstype = engine.parse_statfs(statfs_buffer(engine.MNT_IGNORE_OWNERSHIP | 0x1000, "/Volumes/Example Disk"))
    check(flags & engine.MNT_IGNORE_OWNERSHIP and point == "/Volumes/Example Disk" and fstype == "apfs",
          f"statfs flags, mount point and fs type parsed ({flags:#x}, {point!r}, {fstype!r})")
    found = engine.parse_statfs(statfs_buffer(0x1000, "/n", "a" * 15))
    check(found[2] == "a" * 15, f"statfs fs type name stops at its 16-byte field ({found[2]!r})")
    check(engine.MNT_IGNORE_OWNERSHIP == 0x00200000, "MNT_IGNORE_OWNERSHIP value")
    devices = {"/": 1, "/dev": 2, "/System/Volumes/Data": 3, "/Volumes/Example Disk": 9, "/media/stick": 9,
               "/Volumes/Example Disk/colima": 9, "/Users/u": 3, "/media/stick/x": 9}

    def device_of(path):
        if str(path).endswith("/home"):
            raise AssertionError("autofs mount point was touched")
        return devices[str(path)]
    options = engine.mount_options("/Volumes/Example Disk/colima", engine.parse_mounts(MOUNTS_DARWIN), device_of)
    check(options is not None and "noowners" in options, "mount table: noowners volume found by device")
    options = engine.mount_options("/Users/u", engine.parse_mounts(MOUNTS_DARWIN), device_of)
    check(options is not None and "noowners" not in options, "mount table: firmlinked path maps to its data volume")
    options = engine.mount_options("/media/stick/x", engine.parse_mounts(MOUNTS_LINUX), device_of)
    check(options is not None and "noowners" in options, "mount table: Linux format parsed")
    check(engine.mount_options("/elsewhere", engine.parse_mounts(MOUNTS_DARWIN), lambda p: 77 if p == "/elsewhere"
                               else devices[str(p)] if not str(p).endswith("/home") else 0) is None,
          "mount table: no matching mount is unknown")

    def probe(statfs_result, mounts):
        return engine.ownership_probe(statfs=lambda path: statfs_result, mount_table=lambda: mounts,
                                      device_of=device_of)("/Volumes/Example Disk/colima")
    flagged = (engine.MNT_IGNORE_OWNERSHIP | 0x1000, "/Volumes/Example Disk", "apfs")
    plain = (0x1000, "/Volumes/Example Disk", "apfs")
    enforced_mounts = MOUNTS_DARWIN.replace(", noowners", "")
    check(probe(flagged, enforced_mounts) is True, "statfs flag alone detects ownership-disabled")
    check(probe(plain, MOUNTS_DARWIN) is True, "mount option alone detects ownership-disabled")
    check(probe(plain, enforced_mounts) is False, "both methods enforced: ownership enforced")
    check(probe(None, enforced_mounts) is False, "mount table alone can show enforcement")
    check(probe(plain, None) is False, "statfs alone can show enforcement")
    check(probe(None, None) is None, "neither method available: unknown")
    # macOS network and FUSE mounts are skipped in the mount table, so statfs's type name decides:
    # their owner and mode come from another system and are never evidence.
    network = MOUNTS_DARWIN.replace(", noowners", "") + "//u@server/share on /Volumes/Example Disk (smbfs, nodev, nosuid)\n"
    for fstype in ("nfs", "smbfs", "afpfs", "webdav", "cifs", "autofs", "macfuse", "osxfuse", "fusefs", "fuse-t", ""):
        verdict = probe((0x1000, "/Volumes/Example Disk", fstype), network)
        check(verdict is None, f"statfs type {fstype!r}: unclassified, never enforced ({verdict})")
        verdict = probe((0x1000, "/Volumes/Example Disk", fstype), None)
        check(verdict is None, f"statfs type {fstype!r} without a mount table: unclassified ({verdict})")
    check(probe((0x1000, "/Volumes/Example Disk", "apfs"), network) is False, "statfs type apfs: enforced (control)")
    # Task 2 review, Minor 1: a type missing from the deny list (FSKit's lifs, fskit, ftp, an
    # unknown name) or a mount without MNT_LOCAL is unclassified. Only local apfs and hfs count.
    check(engine.MNT_LOCAL == 0x1000, "MNT_LOCAL value")
    for fstype in ("lifs", "fskit", "ftp", "zfs", "apfs", "hfs"):
        for mounts in (enforced_mounts, None):
            verdict = probe((0, "/Volumes/Example Disk", fstype), mounts)
            check(verdict is None, f"statfs type {fstype!r} without MNT_LOCAL: unclassified ({verdict}, "
                                   f"{'table' if mounts else 'no table'})")
            verdict = probe((engine.MNT_IGNORE_OWNERSHIP, "/Volumes/Example Disk", fstype), mounts)
            check(verdict is None, f"statfs type {fstype!r} flagged noowners without MNT_LOCAL: unclassified ({verdict})")
    for fstype in ("lifs", "fskit", "ftp", "zfs", "ufs", "msdos", "exfat"):
        verdict = probe((0x1000, "/Volumes/Example Disk", fstype), enforced_mounts)
        check(verdict is None, f"local statfs type {fstype!r} outside apfs/hfs: unclassified ({verdict})")
    check(probe((0x1000, "/Volumes/Example Disk", "hfs"), enforced_mounts) is False, "local hfs: enforced (control)")
    check(probe((0x1000 | engine.MNT_IGNORE_OWNERSHIP, "/Volumes/Example Disk", "hfs"), enforced_mounts) is True,
          "local hfs flagged noowners: ownership ignored (control)")
    world = World()
    try:
        for trust in ({}, {engine.TRUST_NOOWNERS: "1"}):
            nfs = engine.ownership_probe(statfs=lambda path: (0x1000, "/", "nfs"), mount_table=lambda: None)
            found = refusal(lambda: engine.check_socket(world.sock, world.home, environ=trust, ignores_ownership=nfs,
                                                        acl_of=lambda path: False))
            check(found is not None and found.reason == "socket_ownership_unenforced"
                  and "mount not classified" in found.detail,
                  f"a socket on an nfs mount is refused with {sorted(trust) or ['no trust']} ({found})")
    finally:
        world.close()
    # Filesystems whose owner and mode are synthesized or remote say nothing about who made the socket.
    for fstype in ("vfat", "exfat", "msdos", "ntfs", "ntfs3", "fuseblk", "fuse.gocryptfs", "9p", "virtiofs"):
        table = f"/dev/sda1 on / type ext4 (rw,relatime)\n/dev/sdb1 on /media/stick type {fstype} (rw,uid=1000)\n"
        verdict = engine.ownership_probe(statfs=lambda path: None, mount_table=lambda: table,
                                         device_of=lambda path: 1 if str(path) == "/" else 9)("/media/stick/x")
        check(verdict is None, f"{fstype} mount: ownership unreliable, never enforced ({verdict})")
        verdict = engine.ownership_probe(statfs=lambda path: (engine.MNT_IGNORE_OWNERSHIP, "/media/stick", "apfs"),
                                         mount_table=lambda: table,
                                         device_of=lambda path: 1 if str(path) == "/" else 9)("/media/stick/x")
        check(verdict is None, f"{fstype} mount: unreliable even when statfs flags ownership ({verdict})")
    table = "/dev/sda1 on / type ext4 (rw,relatime)\n/dev/sdb1 on /media/stick type xfs (rw)\n"
    verdict = engine.ownership_probe(statfs=lambda path: None, mount_table=lambda: table,
                                     device_of=lambda path: 1 if str(path) == "/" else 9)("/media/stick/x")
    check(verdict is False, f"xfs mount: ownership enforced ({verdict})")
    # On the build host the real statfs layout must agree with the mount table.
    if sys.platform == "darwin":
        root = engine.darwin_statfs("/")
        check(root is not None and root[1] == "/", f"live statfs reads the root mount point ({root})")
        # MNT_LOCAL 0x1000 and MNT_ROOTFS 0x4000 are set on /, so a wrong flags offset fails on any host.
        check(root is not None and root[0] & 0x5000 == 0x5000 and not root[0] & engine.MNT_IGNORE_OWNERSHIP,
              f"live statfs flags of / include MNT_LOCAL and MNT_ROOTFS ({root and hex(root[0])})")
        check(root is not None and root[2] == "apfs", f"live statfs reports / as apfs ({root})")
        here = engine.darwin_statfs(str(HERE))
        table = engine.read_mount_table()
        options = engine.mount_options(str(HERE), engine.parse_mounts(table or ""))
        check(here is not None and options is not None
              and bool(here[0] & engine.MNT_IGNORE_OWNERSHIP) == ("noowners" in options),
              f"live statfs and mount table agree for this directory ({here}, {sorted(options or [])})")


def host_route():
    default = ("   route to: 172.30.249.10\ndestination: default\n       mask: default\n"
               "    gateway: 192.0.2.1\n  interface: en1\n      flags: <UP,GATEWAY,DONE,STATIC>\n")
    found = engine.parse_route(0, default, "")
    check(found["destination"] == "default" and found["interface"] == "en1", "route lookup: default route parsed")
    specific = default.replace("destination: default", "destination: 172.30.249.0")
    check(engine.parse_route(0, specific, "")["destination"] == "172.30.249.0", "route lookup: specific route parsed")
    check(engine.parse_route(1, "", "route: writing to routing socket: not in table\n")["destination"] is None,
          "route lookup: no route at all")
    try:
        engine.parse_route(1, "", "route: permission denied\n")
        check(False, "route lookup: other errors fail")
    except RuntimeError:
        check(True, "route lookup: other errors fail")


def isolation_script_failure():
    # The fake engine rejects the isolated bridge, so the isolation check fails after preflight.
    world = World(reject_network_create=True)
    try:
        script = HERE.parent / "pq_postgres/check_private_docker_socket.py"
        result = subprocess.run([sys.executable, "-B", str(script), "--image", IMAGE, "--expect-major", "16"],
                                env=world.env(), text=True, capture_output=True, timeout=60)
        lines = result.stdout.strip().splitlines()
        check(result.returncode == 1 and lines[-1:] == ["FAILED container-hosts: isolation_check_failed"]
              and "Traceback" not in result.stderr,
              f"isolation check error ends with a closed FAILED line ({result.returncode}, {lines[-1:]})")
        rms = [call["argv"] for call in world.calls() if call["argv"][3:4] == ["rm"]]
        check(not any(name in argv for argv in rms for name in ("c-user", "n-user", "crawler_data")),
              "failed isolation check removed nothing it did not create")
    finally:
        world.close()


def isolation_script_pass():
    sys.path.insert(0, str(HERE.parent / "pq_postgres"))
    import check_private_docker_socket as script
    import preflight
    default = {"destination": "default", "gateway": "192.0.2.1", "interface": "en1"}
    saved = engine.host_route, engine.ownership_probe

    def run(world, route=default, probe=None, **extra):
        engine.host_route = lambda address: route
        engine.ownership_probe = (lambda: probe) if probe else saved[1]
        out, err = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                status = preflight.guarded(lambda found: script.checked(found, IMAGE, 16), image=IMAGE,
                                           environ=world.env(**extra))
        finally:
            engine.host_route, engine.ownership_probe = saved
        return status, out.getvalue().strip().splitlines(), err.getvalue()

    def untouched(world, original):
        state = json.loads(world.scenario.read_text())
        return all(state[kind] == original[kind] for kind in ("containers", "networks", "volumes"))

    for route, line in ((default, "only the default route via en1"), ({"destination": None}, "no route")):
        world = World()
        try:
            original = json.loads(world.scenario.read_text())
            status, out, err = run(world, route)
            check(status == 0 and out[-1:] == ["PASS private-docker-isolation postgres 16.16 (fake)"]
                  and not any(item.startswith("Residual") for item in out),
                  f"isolation check passes on the fake engine without a residual ({status}, {out[-1:]}, {err!r})")
            check(any(line in item for item in out if item.startswith("Host route lookup")),
                  f"isolation check states the host route ({line})")
            check(untouched(world, original), "isolation check leaves the engine as it found it")
            creates = [call["argv"] for call in world.calls() if call["argv"][2:4] == ["container", "create"]]
            check(len(creates) == 2 and all("--pull=never" in argv for argv in creates),
                  "isolation check creates two containers and never pulls")
            rms = [call["argv"] for call in world.calls() if call["argv"][3:4] == ["rm"]]
            check(rms and not any(name in argv for argv in rms for name in ("c-user", "n-user", "crawler_data")),
                  "isolation check removed only its own objects")
        finally:
            world.close()
    world = World()
    try:
        ignored = lambda path: True  # noqa: E731
        status, out, _ = run(world, probe=ignored, **{engine.TRUST_NOOWNERS: "1"})
        check(status == 0 and out[-1:] == ["PASS private-docker-isolation postgres 16.16 (fake) residual=noowners-socket"]
              and f"Residual noowners-socket: {engine.NOOWNERS_STATEMENT}" in out,
              f"trusted ownership-disabled socket: PASS line and Residual line state the residual ({out[-2:]})")
        status, out, _ = run(world, probe=ignored)
        check(status == 1 and out[-1:] == ["FAILED container-hosts: socket_ownership_unenforced"],
              f"untrusted ownership-disabled socket: closed failure ({out[-1:]})")
    finally:
        world.close()
    world = World()
    try:
        original = json.loads(world.scenario.read_text())
        status, out, err = run(world, {"destination": "172.30.249.0", "gateway": "bridge100", "interface": "bridge100"})
        check(status == 1 and out[-1:] == ["FAILED container-hosts: isolation_check_failed"]
              and "specific route" in err,
              f"a specific host route into the fixture subnet fails the check ({status}, {out[-1:]})")
        check(untouched(world, original), "the failed check still removed its own objects")
    finally:
        world.close()
    world = World(keep_on_rm=["c-framework-private-pq-"])
    try:
        status, out, err = run(world)
        check(status == 1 and out[-1:] == ["FAILED container-hosts: isolation_check_failed"]
              and "inventory changed" in err,
              f"an object left behind after cleanup fails the check ({status}, {out[-1:]}, {err!r})")
    finally:
        world.close()
    world = World(fail_on_rm={"c-framework-private-pq-": "Error response from daemon: permission denied"})
    try:
        status, out, err = run(world)
        check(status == 1 and out[-1:] == ["FAILED container-hosts: isolation_check_failed"]
              and "rm failed" in err,
              f"a cleanup error fails the check and is reported ({status}, {out[-1:]}, {err!r})")
    finally:
        world.close()


def ready_and_environment():
    world = World(volumes=[{"Name": "fw-pq-native-x", "Labels": {}}],
                  artifact_sha256={"fw-pq-native-x": GOOD_DIGEST})
    try:
        manifest = world.root / "artifacts.json"
        manifest.write_text(json.dumps([{"name": "native", "volume": "fw-pq-native-x",
                                         "manifest": "native-artifacts.sha256", "sha256": GOOD_DIGEST}]))
        hostile = {"DOCKER_HOST": "tcp://203.0.113.9:2375", "DOCKER_CONTEXT": "evil",
                   "DOCKER_TLS_VERIFY": "0", "DOCKER_CONFIG": str(world.root / "evil-config")}
        status, last, _ = world.preflight("--image", IMAGE, "--artifacts", str(manifest), **hostile)
        check(status == 0 and last == "READY", f"ready with artifacts and hostile DOCKER_* ({status}, {last!r})")
        calls = world.calls()
        check(calls and all(not call["docker_env"] for call in calls), "no DOCKER_* variable reaches docker")
        check(calls[0]["argv"] == ["context", "inspect", "colima"], "default context is colima")
        check(all(call["argv"][:2] == ["--host", f"unix://{os.path.realpath(world.sock)}"] for call in calls[1:]),
              "every engine call is pinned to the checked socket")
        check(not any("--context" in call["argv"] or "evil" in " ".join(call["argv"]) for call in calls),
              "DOCKER_CONTEXT and DOCKER_HOST are never used")
        runs = [call["argv"] for call in calls if "run" in call["argv"][2:3]]
        check(runs and all({"--rm", "--network"} <= set(run) and "--pull" in run
                           and run[run.index("--pull") + 1] == "never"
                           and run[run.index("--network") + 1] == "none" for run in runs),
              "artifact digest container is offline and never pulls")
        check(runs and all(run[run.index("--cap-drop") + 1] == "ALL" if "--cap-drop" in run else False
                           for run in runs), "artifact check container drops every capability")
        check(runs and all("sha256sum -c --quiet" in run[-3] for run in runs),
              "a plain artifact re-checks every listed file at use")
    finally:
        world.close()
    world = World(volumes=[{"Name": "fw-pq-native-x", "Labels": {}}],
                  artifact_sha256={"fw-pq-native-x": GOOD_DIGEST})
    try:
        manifest = world.root / "artifacts.json"
        manifest.write_text(json.dumps([{"name": "native", "volume": "fw-pq-native-x", "sealed": True,
                                         "manifest": "framework-tree.sha256", "sha256": GOOD_DIGEST}]))
        status, last, _ = world.preflight("--image", IMAGE, "--artifacts", str(manifest))
        check(status == 0 and last == "READY", f"ready with a sealed artifact ({status}, {last!r})")
        runs = [call["argv"] for call in world.calls() if "run" in call["argv"][2:3]]
        check(runs and all("no framework-verified marker" in run[-3] and "cmp -s - framework-tree.sha256" in run[-3]
                           and "--read-only" in run for run in runs),
              "a sealed artifact needs the verified marker and an unchanged tree at use")
        status, last, _ = world.preflight("--image", IMAGE, FRAMEWORK_CONTAINER_HOSTS="required")
        check(status == 0 and last == "READY", "ready in required mode")
    finally:
        world.close()


def context_resolution():
    check(engine.resolve_context(None, {}) == "colima", "context defaults to colima")
    check(engine.resolve_context(None, {"FRAMEWORK_CONTAINER_CONTEXT": "desktop-linux"}) == "desktop-linux",
          "FRAMEWORK_CONTAINER_CONTEXT selects the context")
    check(engine.resolve_context("colima-x", {"FRAMEWORK_CONTAINER_CONTEXT": "desktop-linux"}) == "colima-x",
          "--context overrides the environment")
    check(engine.resolve_context(None, {"DOCKER_CONTEXT": "evil"}) == "colima", "DOCKER_CONTEXT is ignored")
    world = World(contexts={})
    try:
        desktop = World.make_socket(world.home / ".docker/run/docker.sock")
        scenario = json.loads(world.scenario.read_text())
        scenario["contexts"] = {"desktop-linux": f"unix://{desktop}"}
        world.scenario.write_text(json.dumps(scenario))
        status, last, _ = world.preflight(FRAMEWORK_CONTAINER_CONTEXT="desktop-linux")
        check(status == 0 and last == "READY", f"desktop-linux socket allowlisted ({last!r})")
        status, last, _ = world.preflight("--context", "colima", FRAMEWORK_CONTAINER_CONTEXT="desktop-linux")
        check(last == "SKIPPED container-hosts: context_absent", "--context wins over the environment")
    finally:
        world.close()


def cleanup():
    token = "f00d" * 4
    key = "framework.fixture.test"
    world = World(
        misbehave_filter=True,
        containers=[{"Id": "c-user", "Names": "crawler-db-1", "Labels": {}},
                    {"Id": "c-near", "Names": "near", "Labels": {key: token + "0"}},
                    {"Id": "c-own", "Names": "own", "Labels": {key: token}}],
        networks=[{"Id": "n-user", "Name": "crawler_default", "Labels": {}, "Subnets": ["172.18.0.0/16"]},
                  {"Id": "n-own", "Name": "own", "Labels": {key: token}, "Subnets": ["172.30.249.0/24"]}],
        volumes=[{"Name": "crawler_data", "Labels": {}},
                 {"Name": "other_label", "Labels": {"unrelated": token}},
                 {"Name": "v-own", "Labels": {key: token}}])
    try:
        found = engine.connect(environ=world.env())
        removed = found.cleanup(key, token)
        rms = [call["argv"][2:] for call in world.calls() if call["argv"][3:4] == ["rm"]]
        named = {item for argv in rms for item in argv[2:] if not item.startswith("-")}
        check(named == {"c-own", "n-own", "v-own"}, f"cleanup names only labelled objects ({sorted(named)})")
        check(removed == {"containers": ["c-own"], "networks": ["n-own"], "volumes": ["v-own"]},
              "cleanup reports what it removed")
        check(all("--volumes" in argv for argv in rms if argv[0] == "container"),
              "container removal drops anonymous volumes")
        order = [argv[0] for argv in rms]
        check(order == ["container", "network", "volume"], f"containers go before networks and volumes ({order})")
        listings = [call["argv"] for call in world.calls()
                    if call["argv"][2:3] == ["ps"] or call["argv"][2:4] in (["network", "ls"], ["volume", "ls"])]
        check(listings and all(f"label={key}={token}" in argv for argv in listings),
              "every cleanup listing filters on the fixture label")
        for bad in ("", "x" * 3, "a=b", "--all"):
            try:
                found.cleanup(key, bad)
                check(False, f"cleanup refuses token {bad!r}")
            except ValueError:
                check(True, f"cleanup refuses token {bad!r}")
        before = len(world.calls())
        inventory = found.inventory()
        check(inventory["containers"] and inventory["networks"] and inventory["volumes"]
              and len(world.calls()) > before, "inventory lists containers, networks and volumes")
        check(all(call["argv"][3:4] != ["rm"] for call in world.calls()[before:]), "inventory is read-only")
    finally:
        world.close()
    # Objects that disappear between listing and inspection or removal are already gone.
    world = World(
        containers=[{"Id": "c-user", "Names": "crawler-db-1", "Labels": {}},
                    {"Id": "c-gone", "Names": "gone", "Labels": {key: token}},
                    {"Id": "c-own", "Names": "own", "Labels": {key: token}}],
        networks=[{"Id": "n-user", "Name": "crawler_default", "Labels": {}, "Subnets": ["172.18.0.0/16"]},
                  {"Id": "n-own", "Name": "own", "Labels": {key: token}, "Subnets": ["172.30.249.0/24"]}],
        volumes=[{"Name": "crawler_data", "Labels": {}}, {"Name": "v-own", "Labels": {key: token}}],
        vanish_on_inspect=["c-gone"], vanish_on_rm=["n-own"])
    try:
        found = engine.connect(environ=world.env())
        removed = found.cleanup(key, token)
        check(removed == {"containers": ["c-own"], "networks": [], "volumes": ["v-own"]},
              f"cleanup continues past objects that vanished ({removed})")
        rms = [call["argv"][2:] for call in world.calls() if call["argv"][3:4] == ["rm"]]
        named = {item for argv in rms for item in argv[2:] if not item.startswith("-")}
        check(named == {"c-own", "n-own", "v-own"}, f"vanished objects are not removed again ({sorted(named)})")
    finally:
        world.close()
    world = World(containers=[{"Id": "c-own", "Names": "own", "Labels": {key: token}}],
                  fail_on_inspect=["c-own"])
    try:
        found = engine.connect(environ=world.env())
        try:
            found.cleanup(key, token)
            check(False, "cleanup stops on an inspection error that is not a missing object")
        except RuntimeError:
            check(True, "cleanup stops on an inspection error that is not a missing object")
        check(all(call["argv"][3:4] != ["rm"] for call in world.calls()), "nothing removed after the error")
    finally:
        world.close()
    # A removal error that is not "this object is missing" stops cleanup and is raised.
    for name, message in (
            ("c-own", "Error response from daemon: permission denied"),
            ("v-own", "Error response from daemon: remove v-own: no such volume driver: local2"),
            ("c-own", "Error response from daemon: No such container: c-other"),
            ("n-own", "Error response from daemon: network n-own is in use; no such network endpoint")):
        world = World(containers=[{"Id": "c-own", "Names": "own", "Labels": {key: token}}],
                      networks=[{"Id": "n-own", "Name": "own", "Labels": {key: token}, "Subnets": []}],
                      volumes=[{"Name": "v-own", "Labels": {key: token}}],
                      fail_on_rm={name: message})
        try:
            found = engine.connect(environ=world.env())
            try:
                found.cleanup(key, token)
                raised = None
            except RuntimeError as error:
                raised = error
            check(raised is not None and "rm failed" in str(raised),
                  f"cleanup raises on rm error {message!r} ({raised})")
        finally:
            world.close()
    for message, name, gone in (
            ("Error response from daemon: No such container: c-own", "c-own", True),
            ("Error: No such object: c-own", "c-own", True),
            ("Error response from daemon: network n-own not found", "n-own", True),
            ("Error response from daemon: get v-own: no such volume", "v-own", True),
            ("Error response from daemon: No such container: c-own2", "c-own", False),
            ("Error response from daemon: permission denied: no such volume", "v-own", False),
            ("warning: No such container: c-own", "c-own", False),
            ("Error response from daemon: get v-own: no such volume plugin", "v-own", False),
            ("note: Error response from daemon: No such container: c-own", "c-own", False),
            ("x Error: No such object: c-own", "c-own", False),
            ("Error response from daemon: get v.own: no such volume", "v.own", True),
            ("Error response from daemon: get vXown: no such volume", "v.own", False),
            ("Error response from daemon: network nXown not found", "n.own", False)):
        check(engine.missing_object(message + "\n", name) is gone,
              f"not-found wording {message!r} for {name}: {'gone' if gone else 'an error'}")


def labels():
    key, token = engine.new_label()
    check(key == engine.LABEL_KEY and len(token) == 32 and int(token, 16) >= 0, "fresh random fixture label")
    check(engine.new_label()[1] != token, "labels differ per run")


def main():
    for section in (context_resolution, skip_codes, failures, noowners, detection, host_route,
                    ready_and_environment, cleanup, isolation_script_failure, isolation_script_pass, labels):
        try:
            section()
        except Exception as error:  # a crashing section is a failure, and the others still run
            check(False, f"{section.__name__} raised {type(error).__name__}: {error}")
    left = [str(root) for root in World.roots if root.exists()]
    check(not left, f"no temporary directory is left ({left})")
    if FAILURES:
        print(f"{len(FAILURES)} engine check(s) failed")
        sys.exit(1)
    print("engine and preflight checks passed")


if __name__ == "__main__":
    main()
