"""Offline checks for topology.py, linux_peer_probe.py and the hosts_postgres02.py record checks.

No container engine is contacted. A simulated engine answers the calls topology.py
makes, records every argument vector and fails a case on any bind mount, host path
in a mount, pull, image named other than by exact ID, or object without the run's
label. Isolation faults are planted one at a time and each must be refused.
"""
import contextlib
import io
import json
from pathlib import Path
import re
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "test/pq_postgres"))
sys.path.insert(0, str(ROOT / "test/pq_sql_server"))
import engine as engine_module  # noqa: E402
import topology  # noqa: E402
import hosts_postgres02 as hosts  # noqa: E402
import linux_peer_probe  # noqa: E402

IMAGE = "sha256:" + "ab" * 32
FAILURES = []
NATIVE, STAGE = "fw-pq-native-0123456789abcdef", "fw-pq-stage-0123456789ab-dev"


def check(condition, description):
    print(("ok   " if condition else "FAIL ") + description)
    if not condition:
        FAILURES.append(description)


def raises(call, kind):
    try:
        call()
    except kind as error:
        return error
    return None


class Result:
    def __init__(self, returncode=0, stdout="", stderr=""):
        self.returncode, self.stdout, self.stderr = returncode, stdout, stderr


def option_values(argv, name):
    return [argv[i + 1] for i, item in enumerate(argv) if item == name and i + 1 < len(argv)]


class SimEngine:
    """Simulated engine state. `faults` plants one isolation fault by name."""

    def __init__(self, faults=(), volumes=(NATIVE, STAGE)):
        self.calls = []
        self.faults = set(faults)
        self.residuals = ()
        self.networks = {}
        self.volumes = {name: {"Name": name, "Labels": {"framework.fixture.pq-containers.artifact": "x"}}
                        for name in volumes}
        self.containers = {}
        self.copies = []
        self.removed = []
        self.images = {IMAGE: {"Id": IMAGE, "Os": "linux", "Architecture": "arm64"}}

    def image(self, image_id):
        if image_id not in self.images:
            raise engine_module.Skip(f"image_absent:{image_id}")
        return self.images[image_id]

    def _labels(self, argv):
        return dict(item.split("=", 1) for item in option_values(argv, "--label"))

    def run(self, *argv, check=True, timeout=45, data=None, binary=False):
        argv = tuple(map(str, argv))
        self.calls.append((argv, data))
        joined = " ".join(argv)
        if "type=bind" in joined or "--volume" in argv or "-v" in argv or re.search(r"src=/", joined):
            raise AssertionError(f"bind mount or host path in {argv}")
        if argv[0] == "run" or argv[:2] == ("container", "create"):
            if "--pull=never" not in argv and not ("--pull" in argv and argv[argv.index("--pull") + 1] == "never"):
                raise AssertionError(f"a container without --pull never: {argv}")
            if not any(re.fullmatch(r"sha256:[0-9a-f]{64}", item) for item in argv):
                raise AssertionError(f"an image not named by exact ID: {argv}")
        result = self._answer(argv, data)
        if check and result.returncode:
            raise RuntimeError(f"docker {argv[0]} {argv[1] if len(argv) > 1 else ''} failed with exit {result.returncode}")
        return result

    def _answer(self, argv, data):
        if argv[:2] == ("network", "create"):
            name = argv[-1]
            options = dict(item.split("=", 1) for item in option_values(argv, "-o") + option_values(argv, "--opt"))
            if "isolated_gateway_off" in self.faults:
                options.pop("com.docker.network.bridge.gateway_mode_ipv4", None)
            self.networks[name] = {"Name": name, "Id": "n-" + name, "Labels": self._labels(argv),
                                   "Internal": "--internal" in argv and "not_internal" not in self.faults,
                                   "EnableIPv6": "ipv6" in self.faults, "Driver": option_values(argv, "--driver")[0],
                                   "Options": options, "IPAM": {"Config": [{"Subnet": option_values(argv, "--subnet")[0]}]}}
            return Result(0, "n-" + name + "\n")
        if argv[:2] == ("network", "inspect"):
            entry = dict(self.networks[argv[2]])
            members = {f"c-{n}": {"Name": n} for n, c in self.containers.items() if c["network"] == argv[2]}
            if "stranger_on_network" in self.faults:
                members["c-stranger"] = {"Name": "stranger"}
            entry["Containers"] = members
            return Result(0, json.dumps([entry]))
        if argv[:2] == ("volume", "create"):
            self.volumes[argv[-1]] = {"Name": argv[-1], "Labels": self._labels(argv)}
            return Result(0, argv[-1] + "\n")
        if argv[:2] == ("volume", "inspect"):
            if argv[2] not in self.volumes:
                return Result(1, "", f"Error response from daemon: get {argv[2]}: no such volume")
            return Result(0, json.dumps([self.volumes[argv[2]]]))
        if argv[:2] == ("container", "create"):
            name = option_values(argv, "--name")[0]
            mounts = []
            for spec in option_values(argv, "--mount"):
                parts = dict(part.split("=", 1) for part in spec.split(",") if "=" in part)
                mounts.append({"Type": parts["type"], "Name": parts["src"], "Source": f"/var/lib/docker/volumes/{parts['src']}/_data",
                               "Destination": parts["dst"], "RW": "readonly" not in spec.split(",")})
            networks = option_values(argv, "--network")
            self.containers[name] = {"name": name, "labels": self._labels(argv), "network": networks[0] if networks else None,
                                     "ip": (option_values(argv, "--ip") or [""])[0], "mounts": mounts, "state": "created",
                                     "argv": argv}
            return Result(0, "c-" + name + "\n")
        if argv[:2] == ("container", "start"):
            self.containers[argv[2]]["state"] = "running"
            return Result(0, argv[2] + "\n")
        if argv[0] == "cp":
            target = argv[-1]
            name, _, path = target.partition(":")
            with tarfile.open(fileobj=io.BytesIO(data)) as archive:
                members = {m.name: (m.mode, m.uid, m.gid, m.type) for m in archive.getmembers()}
            self.copies.append((name, path, members, self.containers[name]["state"]))
            return Result(0)
        if argv[:2] == ("container", "inspect"):
            return Result(0, json.dumps([self._inspect(argv[2])]))
        if argv[:2] == ("container", "rm"):
            self.removed.append(argv[-1])
            self.containers.pop(argv[-1], None)
            return Result(0)
        if argv[0] == "exec":
            return self._exec(argv)
        return Result(2, "", f"simulated engine does not implement {argv}")

    def _inspect(self, name):
        c = self.containers[name]
        mounts = [dict(m) for m in c["mounts"]]
        role = name.rsplit("-", 2)[-2] + "-" + name.rsplit("-", 1)[-1] if name.endswith(("host-a", "host-b")) else "app"
        if "bind_mount" in self.faults and role == "host-b":
            mounts.append({"Type": "bind", "Source": "/Volumes/Example/x", "Destination": "/x", "RW": False})
        if "writable_native" in self.faults and role == "app":
            for m in mounts:
                if m["Destination"] == "/opt/framework-pq":
                    m["RW"] = True
        if "writable_socket_on_app" in self.faults and role == "app":
            for m in mounts:
                if m["Destination"] == topology.SOCKET_EXPORT:
                    m["RW"] = True
        if "engine_socket" in self.faults and role == "host-a":
            mounts.append({"Type": "volume", "Name": "x", "Source": "/var/run/docker.sock",
                           "Destination": "/var/run/docker.sock", "RW": True})
        networks = {c["network"]: {"IPAddress": c["ip"]}}
        if "second_network" in self.faults and role == "app":
            networks["bridge"] = {"IPAddress": "172.17.0.2"}
        ports = {"5432/tcp": [{"HostIp": "0.0.0.0", "HostPort": "5432"}]} if "published" in self.faults and role == "host-a" else {}
        labels = dict(c["labels"])
        if "wrong_label" in self.faults and role == "host-b":
            labels[topology.LABEL_KEY] = "0" * 32
        options = ["no-new-privileges"] if "no_new_privileges_off" not in self.faults else []
        return {"Name": "/" + name, "Config": {"Labels": labels},
                "HostConfig": {"PublishAllPorts": "publish_all" in self.faults and role == "app", "PortBindings": {},
                               "Binds": None, "Privileged": "privileged" in self.faults and role == "host-a",
                               "SecurityOpt": options, "RestartPolicy": {"Name": "no"},
                               "Memory": 640 << 20, "PidsLimit": 128, "NetworkMode": c["network"]},
                "NetworkSettings": {"Ports": ports, "Networks": networks}, "Mounts": mounts,
                "State": {"Status": c["state"]}}

    def _exec(self, argv):
        name = next(item for item in argv[1:] if item in self.containers)
        role = "host-a" if name.endswith("host-a") else "host-b" if name.endswith("host-b") else "app"
        command = list(argv[argv.index(name) + 1:])
        if command == ["cat", "/proc/net/route"]:
            gateway = "00000000\t0100A8C0" if "default_route" in self.faults and role == "host-b" else "00F91EAC\t00000000"
            return Result(0, "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n"
                             f"eth0\t{gateway}\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n")
        if command == ["cat", "/proc/net/ipv6_route"]:
            device = "eth0" if "default_route_v6" in self.faults and role == "app" else "lo"
            return Result(0, "00000000000000000000000000000000 00 00000000000000000000000000000000 00 "
                             f"00000000000000000000000000000000 00000000 00000001 00000000 00200001 {device}\n")
        if command[:2] == ["python3", "-I"] and topology.TEST_NET in command:
            return Result(0, "reachable\n" if "egress" in self.faults and role == "app" else "ENETUNREACH\n")
        return Result(2, "", f"simulated exec not implemented: {command}")

    def output(self, *argv, **kw):
        return self.run(*argv, **kw).stdout

    def inspect(self, kind, *names):
        return json.loads(self.output(kind, "inspect", *names))

    def cleanup(self, key, token):
        removed = {"containers": [], "networks": [], "volumes": []}
        for name, c in list(self.containers.items()):
            if c["labels"].get(key) == token:
                removed["containers"].append(name)
                del self.containers[name]
        for name, n in list(self.networks.items()):
            if n["Labels"].get(key) == token:
                removed["networks"].append(name)
                del self.networks[name]
        for name, v in list(self.volumes.items()):
            if (v["Labels"] or {}).get(key) == token:
                removed["volumes"].append(name)
                del self.volumes[name]
        return removed


SOURCES = {"/opt/framework-pq": topology.volume(NATIVE), "/opt/framework-stage": topology.volume(STAGE)}


def fixture_files():
    tmp = Path(tempfile.mkdtemp(prefix="fwtopo-"))
    (tmp / "a.py").write_text("print('a')\n")
    (tmp / "b.py").write_text("print('b')\n")
    return tmp, {"/fixture/a.py": tmp / "a.py", "/fixture/sub/b.py": tmp / "b.py"}


def quiet(call):
    with contextlib.redirect_stdout(io.StringIO()):
        return call()


def creation():
    sim = SimEngine()
    tmp, files = fixture_files()
    hosts_created = quiet(lambda: topology.create(sim, IMAGE, SOURCES, files))
    names = hosts_created.names
    check(set(names) == {"host-a", "host-b", "app"} and all(names[r].endswith("-" + r) for r in names),
          "the topology creates host-a, host-b and app")
    check({sim.containers[names[r]]["ip"] for r in names} == {"172.30.249.10", "172.30.249.11", "172.30.249.12"}
          and sim.containers[names["host-a"]]["ip"] == "172.30.249.10" and sim.containers[names["app"]]["ip"] == "172.30.249.12",
          "each container has its fixed bridge address")
    network = sim.networks[hosts_created.network]
    check(network["Internal"] and network["Options"].get("com.docker.network.bridge.gateway_mode_ipv4") == "isolated"
          and network["IPAM"]["Config"][0]["Subnet"] == "172.30.249.0/24" and network["Driver"] == "bridge",
          "one internal, isolated-gateway bridge on 172.30.249.0/24")
    work = {r: [m for m in sim.containers[names[r]]["mounts"] if m["Destination"] == topology.WORK] for r in names}
    check(all(len(w) == 1 and w[0]["RW"] for w in work.values()) and len({w[0]["Name"] for w in work.values()}) == 3,
          "each container has its own writable work volume")
    for role in names:
        mounts = {m["Destination"]: m for m in sim.containers[names[role]]["mounts"]}
        check(mounts["/opt/framework-pq"]["Name"] == NATIVE and not mounts["/opt/framework-pq"]["RW"]
              and mounts["/opt/framework-stage"]["Name"] == STAGE and not mounts["/opt/framework-stage"]["RW"],
              f"{role} mounts the native and stage volumes read-only")
    socket_mounts = {r: [m for m in sim.containers[names[r]]["mounts"] if m["Destination"] == topology.SOCKET_EXPORT]
                     for r in names}
    check(len(socket_mounts["host-a"]) == 1 and socket_mounts["host-a"][0]["RW"]
          and len(socket_mounts["app"]) == 1 and not socket_mounts["app"][0]["RW"]
          and socket_mounts["app"][0]["Name"] == socket_mounts["host-a"][0]["Name"] and not socket_mounts["host-b"],
          "host-a exports its socket volume read-write and app mounts the same volume read-only; host-b has none")
    copied = {name: (path, members, state) for name, path, members, state in sim.copies}
    check(all(names[r] in copied for r in names), "the fixture scripts arrive in every container by docker cp")
    path, members, state = copied[names["app"]]
    check(path == "/" and state == "created" and members.get("fixture/a.py", (0,))[0] == 0o444
          and members.get("fixture/sub/b.py", (0,))[0] == 0o444 and all(m[1] == 0 and m[2] == 0 for m in members.values()),
          f"scripts are copied before the container starts, root-owned and read-only ({members})")
    creates = [argv for argv, _ in sim.calls if argv[:2] == ("container", "create")]
    check(len(creates) == 3 and all("--pull=never" in a and IMAGE in a and "no-new-privileges" in a and "--restart" in a
                                    and "640m" in a and "--pids-limit" in a for a in creates),
          "every container is created from the exact image ID with --pull never, limits and no-new-privileges")
    check(not any("type=bind" in " ".join(argv) for argv, _ in sim.calls), "no call carries a bind mount")
    key, token = topology.LABEL_KEY, hosts_created.token
    labelled = ([c["labels"] for c in sim.containers.values()] + [n["Labels"] for n in sim.networks.values()]
                + [v["Labels"] for v in sim.volumes.values() if v["Name"] not in (NATIVE, STAGE)])
    check(labelled and all(labels.get(key) == token for labels in labelled), "every created object carries the run's label")
    statements = hosts_created.isolation
    for role in names:
        for clause in ("one network", "no published port", "no IPv4 default route", "no IPv6 default route",
                       "TEST-NET unreachable", "mounts exactly", "no engine socket", "label"):
            check(any(s.startswith(role + ":") and clause in s for s in statements), f"{role} isolation checks {clause}")
    check(any(s.startswith("bridge:") and "internal" in s for s in statements), "the bridge is checked once")
    removed = hosts_created.cleanup()
    check(set(removed["containers"]) == set(names.values()) and len(removed["volumes"]) == 4 and NATIVE in sim.volumes
          and STAGE in sim.volumes, "cleanup removes only the run's containers and volumes, never the artifact volumes")


def shared_work():
    sim = SimEngine()
    _, files = fixture_files()
    created = quiet(lambda: topology.create(sim, IMAGE, SOURCES, files, shared_work=True))
    work = {r: [m["Name"] for m in sim.containers[created.names[r]]["mounts"] if m["Destination"] == topology.WORK]
            for r in created.names}
    check(work["host-a"] == work["host-b"] and work["app"] != work["host-a"]
          and len([v for v in sim.volumes if v.endswith("-work")]) == 2,
          "the single-storage mode shares one work volume between host-a and host-b only")
    created.cleanup()


def isolation_faults():
    faults = ("bind_mount", "writable_native", "writable_socket_on_app", "engine_socket", "second_network",
              "published", "publish_all", "default_route", "default_route_v6", "egress", "not_internal",
              "isolated_gateway_off", "ipv6", "stranger_on_network", "wrong_label", "privileged", "no_new_privileges_off")
    for fault in faults:
        sim = SimEngine(faults={fault})
        _, files = fixture_files()
        error = raises(lambda: quiet(lambda: topology.create(sim, IMAGE, SOURCES, files)), topology.TopologyError)
        check(error is not None, f"an isolation fault is refused: {fault}")
        left = [n for n, c in sim.containers.items() if c["labels"].get(topology.LABEL_KEY)]
        check(not left and not [v for v in sim.volumes.values() if (v["Labels"] or {}).get(topology.LABEL_KEY)]
              and NATIVE in sim.volumes, f"a refused topology is removed by label ({fault})")


def refusals():
    _, files = fixture_files()
    for description, image, sources in (
            ("an image named by tag", "debian:trixie", SOURCES),
            ("a short image ID", "sha256:abcd", SOURCES),
            ("a relative destination", IMAGE, {"opt/x": topology.volume(NATIVE)}),
            ("a destination over the work volume", IMAGE, {"/qa/x": topology.volume(NATIVE)}),
            ("a destination over the socket export", IMAGE, {topology.SOCKET_EXPORT: topology.volume(NATIVE)}),
            ("a missing artifact volume", IMAGE, {"/opt/x": topology.volume("fw-pq-native-missing")}),
            ("a host path given as a volume", IMAGE, {"/opt/x": topology.volume("/Volumes/Example/x")})):
        sim = SimEngine()
        error = raises(lambda: quiet(lambda: topology.create(sim, IMAGE if image == IMAGE else image, sources, files)),
                       (topology.TopologyError, engine_module.Refused))
        check(error is not None and not sim.containers and not sim.networks, f"topology refuses {description} before creating anything")
    error = raises(lambda: topology.create(SimEngine(), IMAGE, SOURCES, {"fixture/a.py": Path(__file__)}),
                   topology.TopologyError)
    check(error is not None, "a fixture file needs an absolute path under /fixture")


def directory_sources():
    sim = SimEngine()
    tmp, files = fixture_files()
    stage = tmp / "stage"
    (stage / "bin").mkdir(parents=True)
    (stage / "bin/tool").write_text("#!/bin/sh\n")
    (stage / "bin/tool").chmod(0o755)
    created = quiet(lambda: topology.create(sim, IMAGE, {"/opt/framework-pq": topology.volume(NATIVE),
                                                         "/fixture-stage": topology.directory(stage)}, files))
    fills = [argv for argv, _ in sim.calls if argv[:2] == ("container", "create") and "--network" in argv
             and argv[argv.index("--network") + 1] == "none"]
    copied = [(n, p, m) for n, p, m, _ in sim.copies if p == "/fill"]
    check(len(fills) == 1 and copied and "bin/tool" in copied[0][2] and copied[0][2]["bin/tool"][0] & 0o100,
          "a host directory is streamed into a new labelled volume by docker cp, keeping execute bits")
    volume = [m for m in sim.containers[created.names["app"]]["mounts"] if m["Destination"] == "/fixture-stage"]
    check(volume and not volume[0]["RW"] and volume[0]["Name"] in sim.volumes
          and sim.volumes[volume[0]["Name"]]["Labels"].get(topology.LABEL_KEY) == created.token,
          "the streamed volume is mounted read-only and carries the run's label")
    check(not any("/Volumes" in " ".join(argv) or str(stage) in " ".join(argv) for argv, _ in sim.calls),
          "no host path appears in any engine argument")
    created.cleanup()


def peer_probe():
    calls = []

    class Fake:
        residuals = ("noowners-socket",)

        def run(self, *argv, **kw):
            calls.append((tuple(map(str, argv)), kw))
            return Result(0, "Linux aarch64\nok\n")

    connected = []

    def connect(context=None, environ=None):
        connected.append(context)
        return Fake()

    saved = linux_peer_probe.engine_module.connect
    linux_peer_probe.engine_module.connect = connect
    try:
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            status = linux_peer_probe.main(["--image", IMAGE, "--context", "colima"])
        argv = calls[0][0] if calls else ()
        check(status == 0 and connected == ["colima"] and argv[:1] == ("run",) and IMAGE in argv
              and ("--pull", "never") == tuple(argv[argv.index("--pull"):argv.index("--pull") + 2])
              and "--network" in argv and argv[argv.index("--network") + 1] == "none"
              and calls[0][1].get("data"), "the IPC peer probe runs through engine.connect with --pull never, no network and stdin")
        check("Residual noowners-socket" in out.getvalue(), "the IPC peer probe prints the engine residual line")
        for bad in ("debian:trixie", "sha256:" + "AB" * 32, "53cc146418fe"):
            calls.clear()
            connected.clear()
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                error = raises(lambda: linux_peer_probe.main(["--image", bad]), SystemExit)
            check(error is not None and error.code == 2 and not calls and not connected,
                  f"the IPC peer probe refuses {bad!r} before contacting the engine")
    finally:
        linux_peer_probe.engine_module.connect = saved


def record_checks():
    log_a = ("1.0 00000 [unknown] s1 LOG:  connection received: host=172.30.249.11 port=40000\n"
             "1.1 00000 fw_guard_reader s1 LOG:  FWPQ installed SQL guard authorized\n"
             "1.2 00000 [unknown] s2 LOG:  connection received: host=[local]\n"
             "1.25 28000 fw_admin s2 FATAL:  peer authentication failed for user \"fw_admin\"\n"
             "1.3 00000 [unknown] s3 LOG:  connection received: host=172.30.249.11 port=40001\n"
             "1.4 28000 fw_wal_receiver s3 FATAL:  FWPQ login profile refused\n"
             "1.5 57P01 fw_guard_reader s1 FATAL:  terminating connection due to administrator command\n")
    receipts = hosts.tcp_receipts(log_a)
    check(receipts == ["172.30.249.11", "172.30.249.11"], f"TCP receipts are read from the server log ({receipts})")
    balance = hosts.receipt_balance(log_a, peers={"172.30.249.11"})
    check(balance == {"receipts": 2, "admitted": 1, "refused": 1, "unexpected": [], "unaccounted": []},
          f"each TCP session is admitted by the guard or refused, matched by its session field ({balance})")
    stray = log_a + "2.0 00000 [unknown] s9 LOG:  connection received: host=172.30.249.12 port=1\n"
    balance = hosts.receipt_balance(stray, peers={"172.30.249.11"})
    check(balance["unexpected"] == ["172.30.249.12"] and balance["unaccounted"] == ["s9"],
          "a receipt from an unexpected peer, with no admission, is reported")
    silent = log_a + ("3.0 00000 [unknown] s7 LOG:  connection received: host=172.30.249.11 port=2\n"
                      "3.1 00000 fw_guard_reader s7 LOG:  statement: SELECT 1\n"
                      "3.2 00000 fw_guard_reader s1 LOG:  FWPQ installed SQL guard authorized\n")
    balance = hosts.receipt_balance(silent, peers={"172.30.249.11"})
    check(balance["unaccounted"] == ["s7"], "a TCP session without its own admission is not accounted by another's")
    secret = "Zm9vYmFyYmF6cXV4cXV1eHF1dXhmb29iYXJiYXpxdXhxdXV4"
    findings = hosts.sentinel_findings("all good\nPASS\n", {"key": secret})
    check(findings == [], "clean output passes the sentinel check")
    for label, text in (("a key fragment", f"x {secret[8:40]} y"), ("a PEM marker", "-----BEGIN PRIVATE KEY-----"),
                        ("a password line", "*:55432:*:fw_admin:abc")):
        found = hosts.sentinel_findings(text, {"key": secret})
        check(found, f"the sentinel check finds {label}")
    covered = {item for _, item, _, _ in hosts.NEGATIVES}
    for needed in ("crossed role certificate", "temporary column grant with grant option", "over-broad /24 HBA rule",
                   "revoked generation", "wrong approval", "wrong role or database OID", "promoted Host B (existing session)",
                   "promoted Host B (fresh session)", "Host A loss", "Host B loss", "lost COMMIT acknowledgment",
                   "tenant T2 visibility", "ungranted projection (42501)"):
        check(any(needed in item for item in covered), f"the negative table records {needed}")
    check(all(row in {f"R{n}" for n in range(1, 11)} and channel for row, _, _, channel in hosts.NEGATIVES),
          "every negative names its row and its observation channel")
    check(set(hosts.ROWS) == {f"R{n}" for n in range(1, 11)}, "the run reports rows R1 to R10")
    line = hosts.pass_line("dev", 10, ("noowners-socket",))
    check(line == "PASS postgres02-container-hosts dev 10/10 residual=noowners-socket", f"the final line ({line})")


def receipt_counts():
    """I-2: the expected TCP receipt count per host is asserted, not only recorded."""
    expected = hosts.EXPECTED_RECEIPTS
    check(set(expected) == {"host-a", "host-b"} and all(
        set(counts) == {"receipts", "admitted", "refused"} and counts["receipts"] == counts["admitted"] + counts["refused"]
        and counts["receipts"] > 0 for counts in expected.values()), f"expected receipts per host ({expected})")
    exact = {"receipts": 3, "admitted": 1, "refused": 2, "unexpected": [], "unaccounted": []}
    want = {"receipts": 3, "admitted": 1, "refused": 2}
    check(hosts.receipt_problems("host-a", exact, want) == [], "matching receipt counts pass")
    for label, change in (("one more admitted session", {"receipts": 4, "admitted": 2}),
                          ("one fewer refused session", {"receipts": 2, "refused": 1}),
                          ("the same total split differently", {"admitted": 2, "refused": 1}),
                          ("an unexpected peer", {"unexpected": ["172.30.249.12"]}),
                          ("an unaccounted session", {"unaccounted": ["s9"]})):
        problems = hosts.receipt_problems("host-a", exact | change, want)
        check(problems and all("host-a" in problem for problem in problems), f"receipt check fails on {label}")
    check(hosts.receipt_problems("host-a", {"receipts": 0, "admitted": 0, "refused": 0, "unexpected": [],
                                            "unaccounted": []}, {"receipts": 0, "admitted": 0, "refused": 0}),
          "a host with no TCP receipt at all fails")


def evidence_checks():
    """I-1/I-3: every negative is tied to facts the fixture observed; a missing or changed one fails."""
    expected = hosts.EXPECTED_EVIDENCE
    names = {item for _, item, _, _ in hosts.NEGATIVES}
    check(set(expected) <= names, f"every expected witness is a recorded negative ({set(expected) - names})")
    for needed in ("crossed role certificate (Host B, same CA)", "crossed role certificate (Host A, SQL CA with WAL DN)",
                   "crossed role certificate (Host A, WAL certificate)", "CA separation (SQL DN from the WAL CA)",
                   "revoked primary reader SELECT", "revoked standby reader SELECT",
                   "migration owner creates a role", "over-broad /24 HBA rule", "wrong approval",
                   "wrong role or database OID", "temporary column grant with grant option", "revoked generation",
                   "promoted Host B (existing session)", "promoted Host B (fresh session)", "tenant T2 visibility",
                   "ungranted projection (42501)"):
        check(needed in names, f"the negative table records {needed}")
    reused = {name for name in expected if name in hosts.FIXTURE_WITNESSES}
    check(reused and reused == set(hosts.FIXTURE_WITNESSES), "the reused-fixture negatives all have expected facts")
    observed = {name: dict(facts) for name, facts in expected.items()}
    check(hosts.evidence_problems(observed, expected) == [], "matching witnesses pass")
    check(hosts.evidence_problems(observed | {"not a negative": {}}, expected), "an extra observed witness fails")
    for name in sorted(expected):
        missing = {key: value for key, value in observed.items() if key != name}
        check(hosts.evidence_problems(missing, expected), f"a missing witness fails ({name})")
        changed = dict(observed)
        first = sorted(expected[name])[0]
        changed[name] = dict(expected[name], **{first: "changed"})
        check(hosts.evidence_problems(changed, expected), f"a changed fact fails ({name}: {first})")
    twice = hosts.Witnesses(expected)
    twice.record("wrong approval", expected["wrong approval"])
    twice.record("wrong approval", expected["wrong approval"])
    check(twice.problems(["wrong approval"]), "a witness reported twice fails")
    once = hosts.Witnesses(expected)
    once.record("wrong approval", expected["wrong approval"])
    check(once.problems(["wrong approval"]) == [], "a witness reported once passes its own check")
    unknown = hosts.Witnesses(expected)
    unknown.record("not a negative", {"outcome": "refused"})
    check(any("not a negative" in problem for problem in unknown.problems()), "a witness that is not expected fails")
    for flag in ("--qualify-sql", "--qualify-standby", "--qualify-fence", "--qualify-tenant", "--qualify-deploy-probe"):
        check(flag in hosts.FIXTURE_FLAGS and any(flag in flags for flags in hosts.FIXTURE_WITNESSES.values()),
              f"the witnesses that need {flag} name it")


def sentinel_capture():
    """M-1: the sentinel scans fd-level output, child-process output and failure tracebacks."""
    secret = "Zm9vYmFyYmF6cXV4cXV1eHF1dXhmb29iYXJiYXpxdXhxdXV4"
    secrets = {"key": secret}

    def child_leak():
        import subprocess
        subprocess.run(["sh", "-c", f"printf '%s\\n' {secret} >&2"], check=True)
        return "done"

    def raise_leak():
        raise AssertionError(f"probe printed {secret!r}")

    def raise_clean():
        raise AssertionError("probe printed 'route-fresh'")

    def clean():
        import subprocess
        print("R1: routed")
        subprocess.run(["sh", "-c", "echo child-line"], check=True)
        return "done"

    for label, body, status, released in (("child output", child_leak, 1, False),
                                          ("a failure message", raise_leak, 1, False),
                                          ("a clean failure", raise_clean, 1, True),
                                          ("clean output", clean, 0, True)):
        out = io.StringIO()
        code, _ = hosts.sentinel_run(body, lambda: secrets, out)
        text = out.getvalue()
        check(code == status and secret not in text and secret[8:40] not in text,
              f"the sentinel holds {label} and never releases the secret (exit {code})")
        if released:
            check(("child-line" in text and "R1: routed" in text) if status == 0 else "route-fresh" in text,
                  f"the sentinel releases {label} once it is clean")
        else:
            check("FAILED sentinel" in text, f"the sentinel reports a finding in {label}")


def fresh_window():
    """N-I1: the revoked-primary-SELECT control activates the standby reader first, so a pool to
    Host B exists, and then asserts that the Fresh read added no session and no statement there."""
    app = "172.30.249.12"
    before = "4.0 00000 [unknown] 70 LOG:  connection received: host=172.30.249.12 port=3\n"
    activated = before + ("5.0 00000 [unknown] 77 LOG:  connection received: host=172.30.249.12 port=5\n"
                          "5.1 00000 qualification_replica 77 LOG:  FWPQ installed standby reader guard authorized\n")
    window = hosts.standby_window(before, activated, activated, app, "qualification_replica")
    check(window == {"standby_activated": 1, "standby_receipts": 0, "standby_statements": 0},
          f"an activated standby with no read after activation is reported as such ({window})")
    expected = hosts.EXPECTED_EVIDENCE["revoked primary reader SELECT"]
    check(expected.get("standby_activated") == 1 and expected.get("standby_receipts") == 0
          and expected.get("standby_statements") == 0,
          f"the revoked primary SELECT control requires an activated standby and nothing on it after ({expected})")
    name = "revoked primary reader SELECT"

    def facts(after, activated_log=activated):
        return {"outcome": "fresh error database", "denied": 1,
                **hosts.standby_window(before, activated_log, after, app, "qualification_replica")}
    check(hosts.evidence_problems({name: facts(activated)}, {name: expected}) == [],
          "the correct router's facts match the expected evidence")
    fallback = activated + "5.2 00000 qualification_replica 77 LOG:  execute <unnamed>: SELECT \"body\" FROM fw_route_marker\n"
    check(hosts.evidence_problems({name: facts(fallback)}, {name: expected}),
          "a router that also reads the standby for Fresh, on the activated pool, fails the control")
    redial = activated + ("6.0 00000 [unknown] 78 LOG:  connection received: host=172.30.249.12 port=6\n"
                          "6.1 00000 qualification_replica 78 LOG:  FWPQ installed standby reader guard authorized\n")
    check(hosts.evidence_problems({name: facts(redial)}, {name: expected}),
          "a router that opens a new standby session for Fresh fails the control")
    check(hosts.evidence_problems({name: facts(before, before)}, {name: expected}),
          "the earlier construction, with the standby never activated, no longer satisfies the control")
    checked = activated + "5.15 00000 qualification_replica 77 LOG:  statement: SELECT 1\n"
    window = hosts.standby_window(before, checked, checked, app, "qualification_replica")
    check(window["standby_statements"] == 0 and window["standby_activated"] == 1,
          f"statements logged while the reader activates are not counted as the read's ({window})")


def sql_refusal_reasons():
    """N-M3: the Host A refused-login witnesses name the refusal reason, not only a FATAL line."""
    import private_bridge_fixture as fixture
    names = ("crossed role certificate (Host A, SQL CA with WAL DN)", "crossed role certificate (Host A, WAL certificate)",
             "CA separation (SQL DN from the WAL CA)")
    for name in names:
        reasons = hosts.EXPECTED_EVIDENCE[name].get("reasons")
        check(bool(reasons) and all(re.fullmatch(r"[0-9A-Z]{5} \S.*", reason) for reason in reasons),
              f"{name}: the expected refusal names its SQLSTATE and message ({reasons})")
    peer = "172.30.249.11"
    expected = hosts.EXPECTED_EVIDENCE[names[0]]

    def log(state, message):
        return (f"1.0 00000 [unknown] s1 LOG:  connection received: host={peer} port=4\n"
                f"1.1 {state} fw_guard_reader s1 FATAL:  {message}\n")
    want_state, want_message = expected["reasons"][0].split(" ", 1)
    facts = dict(fixture.sql_refusal_facts(log(want_state, want_message), peer), outcome="refused")
    check(facts == expected, f"the expected refusal reason is read from the server log ({facts})")
    for label, state, message in (("an unrelated guard refusal", "XX000", "FWPQ SQL guard private input refused"),
                                  ("another SQLSTATE", "08P01", want_message),
                                  ("a terminated session", "57P01", "terminating connection due to administrator command")):
        other = dict(fixture.sql_refusal_facts(log(state, message), peer), outcome="refused")
        check(other != expected, f"a refusal for {label} does not satisfy the witness")


class _FakeHosts:
    def __init__(self, order):
        self.names = {"host-a": "fw-a", "host-b": "fw-b", "app": "fw-app"}
        self.order = order

    def cleanup(self):
        self.order.append("cleanup")
        return {"containers": list(self.names.values())}


def _fake_docker(directory, fail_on):
    script = directory / "docker"
    script.write_text(f"""#!/usr/bin/env python3
import json, sys
argv = sys.argv[1:]
if argv[:2] == ["image", "inspect"]:
    print(json.dumps([{{"Id": argv[2], "Os": "linux", "Architecture": "arm64"}}]))
    sys.exit(0)
sys.exit(1 if {fail_on!r} in argv else 0)
""")
    script.chmod(0o700)
    return script


def early_secrets_fixture():
    """N-M1: the fixture hands its nodes to the secrets hook once keys exist and again before
    cleanup, so a failure at any step after the containers exist is scanned against them."""
    import private_bridge_fixture as fixture
    tmp = Path(tempfile.mkdtemp(prefix="fwsec-"))
    real_create = fixture.container_topology.create
    try:
        for label, fail_on, want in (("a failure before any key exists", "chown", ["secrets", "cleanup"]),
                                     ("a failure after the keys are issued", None, ["secrets", "secrets", "cleanup"])):
            order, seen = [], []
            fixture.container_topology.create = lambda *a, **k: _FakeHosts(order)
            engine = type("E", (), {"docker": str(_fake_docker(tmp, fail_on or "no-such-word")), "env": None,
                                    "target": (), "residuals": ()})()

            def secrets(nodes):
                order.append("secrets")
                seen.append((nodes.primary, nodes.standby, nodes.app, callable(nodes.exec_in)))
            args = fixture.parse(["--native-volume", NATIVE, "--stage-volume", STAGE, "--image", IMAGE,
                                  "--separate-storage", "--qualify-sql"])
            error = raises(lambda: quiet(lambda: fixture.run(args, {"secrets": secrets}, engine=engine)), Exception)
            check(error is not None and order == want and all(item == ("fw-a", "fw-b", "fw-app", True) for item in seen),
                  f"{label}: the secrets hook sees every node before cleanup ({order}, {type(error).__name__})")
    finally:
        fixture.container_topology.create = real_create
        for item in sorted(tmp.iterdir()):
            item.unlink()
        tmp.rmdir()


def early_secrets_live():
    """N-M1: hosts_postgres02 wires the hook, so a failure early in the fixture is withheld when its
    text holds key material that existed at that moment."""
    import base64
    import private_bridge_fixture as fixture
    body = base64.b64encode(bytes(range(48)) * 2).decode()
    pem = "-----BEGIN PRIVATE KEY-----\n" + body + "\n-----END PRIVATE KEY-----\n"

    def exec_in(node, *argv, root=False, binary=False, **kw):
        if node == "fw-b":
            raise __import__("subprocess").CalledProcessError(1, ["docker", "exec"])
        if argv[0] == "find":
            return "/qa/certs/server.key\n" if node == "fw-a" else ""
        return pem.encode() if binary else pem
    nodes = type("N", (), {"primary": "fw-a", "standby": "fw-b", "app": "fw-app", "exec_in": staticmethod(exec_in)})()

    hook_errors = []

    def fake_run(args, hooks, engine=None):
        try:
            hooks.get("secrets", lambda nodes: None)(nodes)
        except Exception as error:  # the hook must not replace the run's own failure
            hook_errors.append(type(error).__name__)
        raise RuntimeError(f"early provisioning failure near {body[10:50]}")
    real_run = fixture.run
    fixture.run = fake_run
    try:
        artifacts = {"native": {"volume": NATIVE}, "stages": {"dev": {"volume": STAGE}}, "build_image": {"id": IMAGE}}
        state, out = {}, io.StringIO()
        code, _ = hosts.sentinel_run(
            lambda: hosts.live(object(), type("A", (), {"profile": "dev"})(), artifacts, state),
            lambda: state["run"].secrets if "run" in state else {}, out)
        text = out.getvalue()
        check(code == 1 and body[10:50] not in text and "FAILED sentinel" in text,
              "an early fixture failure is scanned against the keys that exist at that moment")
        check(hook_errors == [] and any(key.startswith("fw-a:") for key in state["run"].secrets),
              f"a node that cannot be read is skipped by the hook, which keeps the others ({hook_errors})")
    finally:
        fixture.run = real_run


def skipped_nodes_named():
    """F-1: the non-strict secrets collection names (only names) the nodes it could not read."""
    def exec_in(node, *argv, root=False, binary=False, **kw):
        if node == "fw-b":
            raise __import__("subprocess").CalledProcessError(1, ["docker", "exec"])
        if argv[0] == "find":
            return "/qa/certs/server.key\n" if node == "fw-a" else ""
        return b"-----BEGIN PRIVATE KEY-----\nQUJD\n-----END PRIVATE KEY-----\n" if binary else ""
    nodes = type("N", (), {"primary": "fw-a", "standby": "fw-b", "app": "fw-app", "exec_in": staticmethod(exec_in)})()
    run = hosts.Run("dev")
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        run.collect_secrets(nodes, strict=False)
    text = out.getvalue()
    check("fw-b" in text and "fw-a" not in text and "fw-app" not in text and "QUJD" not in text,
          f"the skipped node is named, and nothing else is printed ({text.strip()!r})")
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        error = raises(lambda: run.collect_secrets(nodes), Exception)
    check(error is not None, "the strict collection still fails on an unreadable node")


def single_reads_logs_first():
    """F-2: Run.single snapshots both logs once the activation is reported, before it sends `read`."""
    order = []

    class Child:
        def poll(self):
            return 0
    run = hosts.Run("dev")

    def interactive(ctx, argv):
        def receive(*wanted, seconds=15):
            order.append(("receive",) + wanted)
            return wanted[0]

        def send(line):
            order.append(("send", line))
        return Child(), receive, send
    run.interactive = interactive
    run.common = lambda ctx, mode: (mode, "s", "p0", "p1", "b", "d", "h", "r", "w")
    run.logs = lambda ctx: order.append(("logs",)) or ("A", "B")
    run.finish = lambda child, what: order.append(("finish",)) or "fresh some x\n"
    outcome, activated = run.single(object(), "fresh", 801)
    check(order == [("receive", "fresh activated"), ("logs",), ("send", "read"), ("finish",)]
          and activated == ("A", "B") and outcome == "fresh some x",
          f"single reads the logs after the activation and before sending read ({order})")


def pins():
    """N-M4: the receipt numbers and the negative table are pinned offline."""
    check(hosts.EXPECTED_RECEIPTS == {"host-a": {"receipts": 6, "admitted": 2, "refused": 4},
                                      "host-b": {"receipts": 23, "admitted": 19, "refused": 4}},
          f"the expected receipts are pinned ({hosts.EXPECTED_RECEIPTS})")
    names = [item for _, item, _, _ in hosts.NEGATIVES]
    check(len(names) == len(set(names)) and set(names) == set(hosts.EXPECTED_EVIDENCE),
          "every negative has expected evidence and every expected witness is a negative")


def row_results():
    """Task 7: the machine-readable rows (--result) of a postgres-02 run: every row that ran passes."""
    rows = hosts.row_results(list(hosts.ROWS))
    check(list(rows) == list(hosts.ROWS) and all(entry == {"outcome": "pass", "reason": None} for entry in rows.values()),
          f"every row passes ({rows})")
    short = hosts.row_results([row for row in hosts.ROWS if row != "R7"])
    check(short["R7"] == {"outcome": "not_run", "reason": None}, f"a row that did not run is not_run ({short['R7']})")


def main():
    for section in (creation, shared_work, isolation_faults, refusals, directory_sources, peer_probe, record_checks,
                    receipt_counts, evidence_checks, sentinel_capture, fresh_window, sql_refusal_reasons,
                    early_secrets_fixture, early_secrets_live, skipped_nodes_named, single_reads_logs_first, pins,
                    row_results):
        try:
            section()
        except Exception as error:  # a crashing section is a failure, and the others still run
            check(False, f"{section.__name__} raised {type(error).__name__}: {error}")
    if FAILURES:
        print(f"{len(FAILURES)} topology check(s) failed")
        sys.exit(1)
    print("topology checks passed")


if __name__ == "__main__":
    main()
