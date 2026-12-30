"""Create the container hosts on one internal bridge inside one Linux VM.

`host-a` (172.30.249.10), `host-b` (172.30.249.11) and `app` (172.30.249.12) are
Linux containers that share the VM's kernel, engine and disk. They are not
independent machines. Each is created from one exact image ID with `--pull never`,
its own writable work volume at /qa, and the read-only artifact volumes the caller
names (the native and stage volumes). Host A also exports a socket volume at
/fence-writer that `app` mounts read-only for co-located local IPC. There is no bind
mount: fixture scripts arrive by `docker cp` before a container starts, and a host
directory given as a source is streamed into a new labelled volume the same way.

Every object carries the run's random label and is removed only by that label.
After start, each container is checked against the Task 1 isolation assertions:
one network at its fixed address, no published port, no IPv4 or IPv6 default route,
a kernel refusal ("Network is unreachable") for TEST-NET, exactly the expected
volume mounts with the expected access, no engine socket and the run's label; the
bridge must be internal, IPv4-only, with the isolated gateway mode and only the
run's containers. A failed check removes everything the run created.
"""
import io
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import stat
import sys
import tarfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import engine as engine_module  # noqa: E402

LABEL_KEY = engine_module.LABEL_KEY
SUBNET = engine_module.FIXTURE_SUBNET
ADDRESSES = {"host-a": "172.30.249.10", "host-b": "172.30.249.11", "app": "172.30.249.12"}
ROLES = tuple(ADDRESSES)
WORK = "/qa"
SOCKET_EXPORT = "/fence-writer"
FIXTURE_DIR = "/fixture"
TEST_NET = "192.0.2.1"
LIMITS = ("--restart", "no", "--memory", "640m", "--pids-limit", "128", "--security-opt", "no-new-privileges")
_IMAGE = re.compile(r"sha256:[0-9a-f]{64}")
_VOLUME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}")
EGRESS = ("import errno, socket\n"
          "s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)\n"
          "s.settimeout(3)\n"
          "try:\n"
          "    s.connect((%r, 5432))\n"
          "    print('reachable')\n"
          "except OSError as e:\n"
          "    print(errno.errorcode.get(e.errno, 'other'))\n") % TEST_NET


class TopologyError(Exception):
    pass


def volume(name):
    """A read-only source: an existing engine volume, mounted as it is."""
    return ("volume", name)


def directory(path):
    """A read-only source: a host directory streamed into a new labelled volume (never bind-mounted)."""
    return ("directory", Path(path))


def require(condition, description):
    if not condition:
        raise TopologyError(description)


def _tar(entries):
    """A tar of {relative path: (bytes or None for a directory, mode)}; root-owned, fixed times."""
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for name, (content, mode, link) in sorted(entries.items()):
            info = tarfile.TarInfo(name)
            info.uid = info.gid = 0
            info.uname = info.gname = "root"
            info.mtime = 0
            info.mode = mode
            if link is not None:
                info.type = tarfile.SYMTYPE
                info.linkname = link
                archive.addfile(info)
            elif content is None:
                info.type = tarfile.DIRTYPE
                archive.addfile(info)
            else:
                info.size = len(content)
                archive.addfile(info, io.BytesIO(content))
    return data.getvalue()


def fixture_tar(files):
    """Scripts under /fixture as root-owned, read-only files with their parent directories."""
    entries = {}
    for destination, source in files.items():
        path = PurePosixPath(destination)
        require(path.is_absolute() and path.parts[1:2] == (FIXTURE_DIR[1:],) and ".." not in path.parts
                and len(path.parts) > 2, f"fixture file {destination} must be an absolute path under {FIXTURE_DIR}")
        relative = path.relative_to("/")
        for parent in list(relative.parents)[:-1]:
            entries[str(parent)] = (None, 0o555, None)
        entries[str(relative)] = (Path(source).read_bytes(), 0o444, None)
    return _tar(entries)


def directory_tar(root):
    """The contents of a host directory, keeping links and execute bits, owned by root."""
    root = Path(root).resolve(strict=True)
    entries = {}
    for current, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(dirs + files):
            full = Path(current) / name
            relative = str(full.relative_to(root))
            info = os.lstat(full)
            if stat.S_ISLNK(info.st_mode):
                entries[relative] = (None, 0o777, os.readlink(full))
            elif stat.S_ISDIR(info.st_mode):
                entries[relative] = (None, 0o555, None)
            elif stat.S_ISREG(info.st_mode):
                entries[relative] = (full.read_bytes(), 0o555 if info.st_mode & 0o100 else 0o444, None)
            else:
                raise TopologyError(f"{full} is not a regular file, directory or link")
    return _tar(entries)


class Topology:
    def __init__(self, engine, image, token, shared_work=False):
        self.engine = engine
        self.image = image
        self.token = token
        self.prefix = "fw-pq-hosts-" + token[:12]
        self.network = self.prefix + "-net"
        self.names = {role: f"{self.prefix}-{role}" for role in ROLES}
        self.work = {role: f"{self.prefix}-{role}-work" for role in ROLES}
        if shared_work:  # the older single-storage fixture mode: Host A and Host B share one work volume
            self.work["host-b"] = self.work["host-a"]
        self.socket_volume = self.prefix + "-socket"
        self.read_only = {}
        self.isolation = []

    @property
    def label(self):
        return f"{LABEL_KEY}={self.token}"

    def expected_mounts(self, role):
        mounts = {(self.work[role], WORK, True)}
        mounts |= {(name, destination, False) for destination, name in self.read_only.items()}
        if role == "host-a":
            mounts.add((self.socket_volume, SOCKET_EXPORT, True))
        if role == "app":
            mounts.add((self.socket_volume, SOCKET_EXPORT, False))
        return mounts

    def cleanup(self):
        return self.engine.cleanup(LABEL_KEY, self.token)


def _check_sources(engine, sources):
    for destination, (kind, value) in sources.items():
        path = PurePosixPath(destination)
        require(path.is_absolute() and ".." not in path.parts and len(path.parts) > 1,
                f"read-only destination {destination} must be absolute")
        for reserved in (WORK, SOCKET_EXPORT, FIXTURE_DIR):
            require(path != PurePosixPath(reserved) and PurePosixPath(reserved) not in path.parents,
                    f"read-only destination {destination} overlaps {reserved}")
        if kind == "volume":
            require(isinstance(value, str) and _VOLUME.fullmatch(value) is not None,
                    f"volume source {value!r} is not a plain volume name")
            found = engine.run("volume", "inspect", value, check=False)
            require(found.returncode == 0, f"artifact volume {value} is absent")
        else:
            require(kind == "directory" and Path(value).is_dir(), f"directory source {value} is absent")


def _stream_directory(engine, topology, index, source):
    """Copy a host directory into a new labelled volume through a never-started, offline helper."""
    name = f"{topology.prefix}-ro-{index}"
    helper = f"{topology.prefix}-fill-{index}"
    engine.run("volume", "create", "--label", topology.label, name)
    engine.run("container", "create", "--pull=never", "--name", helper, "--network", "none",
               "--label", topology.label, *engine_module.HELPER_SECURITY,
               "--mount", f"type=volume,src={name},dst=/fill", topology.image, "true")
    try:
        engine.run("cp", "-", f"{helper}:/fill", data=directory_tar(source), binary=True, timeout=300)
    finally:
        engine.run("container", "rm", "--force", helper, check=False)
    return name


def check_container(engine, topology, role):
    """The Task 1 isolation assertions for one container. Returns the statements checked."""
    name = topology.names[role]
    entry = engine.inspect("container", name)[0]
    host = entry["HostConfig"]
    networking = entry["NetworkSettings"]
    said = []

    def holds(condition, clause):
        require(condition, f"{role}: {clause} does not hold")
        said.append(f"{role}: {clause}")

    holds((entry["Config"].get("Labels") or {}).get(LABEL_KEY) == topology.token, "carries the run's label")
    holds(set(networking["Networks"]) == {topology.network}
          and networking["Networks"][topology.network]["IPAddress"] == ADDRESSES[role],
          f"one network at {ADDRESSES[role]}")
    holds(not host.get("PublishAllPorts") and not host.get("PortBindings")
          and not any((networking.get("Ports") or {}).values()), "no published port")
    holds(not host.get("Privileged") and "no-new-privileges" in (host.get("SecurityOpt") or [])
          and (host.get("RestartPolicy") or {}).get("Name") == "no", "unprivileged, no-new-privileges, no restart")
    mounts = entry.get("Mounts") or []
    holds(not host.get("Binds") and all(m.get("Type") == "volume" for m in mounts)
          and {(m.get("Name"), m.get("Destination"), bool(m.get("RW"))) for m in mounts} == topology.expected_mounts(role)
          and len(mounts) == len(topology.expected_mounts(role)),
          "mounts exactly its work volume and the read-only artifact volumes, by volume, with the expected access")
    holds(not any("docker.sock" in (m.get("Source") or "") + (m.get("Destination") or "") for m in mounts),
          "no engine socket")
    ipv4 = engine.output("exec", name, "cat", "/proc/net/route").splitlines()[1:]
    holds(ipv4 and all(row.split()[1] != "00000000" for row in ipv4), "no IPv4 default route")
    ipv6 = engine.output("exec", name, "cat", "/proc/net/ipv6_route").splitlines()
    holds(all(row.split()[0:2] != ["0" * 32, "00"] or row.split()[-1] == "lo" for row in ipv6),
          "no IPv6 default route except on lo")
    outcome = engine.output("exec", "--user", "65534:65534", name, "python3", "-I", "-c", EGRESS, TEST_NET).strip()
    holds(outcome == "ENETUNREACH", "TEST-NET unreachable (Network is unreachable) before transmission")
    return said


def check_bridge(engine, topology):
    bridge = engine.inspect("network", topology.network)[0]
    members = {c.get("Name") for c in (bridge.get("Containers") or {}).values()}
    require(bridge.get("Internal") and not bridge.get("EnableIPv6") and bridge.get("Driver") == "bridge"
            and (bridge.get("Options") or {}).get("com.docker.network.bridge.gateway_mode_ipv4") == "isolated"
            and (bridge.get("Labels") or {}).get(LABEL_KEY) == topology.token
            and members == set(topology.names.values()),
            "bridge: not an internal, IPv4-only, isolated bridge holding only the run's containers")
    return ["bridge: internal, IPv4-only, isolated gateway, labelled, only host-a, host-b and app"]


def create(engine, image_id, sources, fixture_files, *, token=None, shared_work=False):
    """Create, start and check host-a, host-b and app. `sources` maps destination -> volume()/directory()."""
    if not isinstance(image_id, str) or not _IMAGE.fullmatch(image_id):
        raise TopologyError("the image must be named by its exact sha256 ID")
    engine.image(image_id)
    _check_sources(engine, sources)
    scripts = fixture_tar(fixture_files)
    token = token or secrets.token_hex(16)
    topology = Topology(engine, image_id, token, shared_work)
    try:
        engine.run("network", "create", "--driver", "bridge", "--internal", "--subnet", SUBNET,
                   "-o", "com.docker.network.bridge.gateway_mode_ipv4=isolated", "--label", topology.label,
                   topology.network)
        for name in dict.fromkeys(topology.work.values()):
            engine.run("volume", "create", "--label", topology.label, name)
        engine.run("volume", "create", "--label", topology.label, topology.socket_volume)
        for index, (destination, (kind, value)) in enumerate(sorted(sources.items())):
            topology.read_only[destination] = (value if kind == "volume"
                                               else _stream_directory(engine, topology, index, value))
        for role in ROLES:
            mounts = ["--mount", f"type=volume,src={topology.work[role]},dst={WORK}"]
            for destination, name in sorted(topology.read_only.items()):
                mounts += ["--mount", f"type=volume,src={name},dst={destination},readonly"]
            if role == "host-a":
                mounts += ["--mount", f"type=volume,src={topology.socket_volume},dst={SOCKET_EXPORT}"]
            if role == "app":
                mounts += ["--mount", f"type=volume,src={topology.socket_volume},dst={SOCKET_EXPORT},readonly"]
            engine.run("container", "create", "--pull=never", "--name", topology.names[role],
                       "--network", topology.network, "--ip", ADDRESSES[role], "--label", topology.label,
                       *LIMITS, *mounts, image_id, "sleep", "infinity")
            engine.run("cp", "-", f"{topology.names[role]}:/", data=scripts, binary=True)
            engine.run("container", "start", topology.names[role])
        for role in ROLES:
            topology.isolation += check_container(engine, topology, role)
        topology.isolation += check_bridge(engine, topology)
        route = engine_module.host_route(ADDRESSES["host-a"]) if hasattr(engine, "endpoint") else None
        if route is not None:
            require(route["destination"] in (None, "default"), "this host has a specific route to the fixture subnet")
            topology.isolation.append("host: no route more specific than the default route to 172.30.249.10")
    except BaseException:
        topology.cleanup()
        raise
    return topology
