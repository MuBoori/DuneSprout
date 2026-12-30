"""Offline stand-in for the Docker CLI used by test_engine.py.

The scenario is a JSON file named by FAKE_DOCKER_SCENARIO. Every invocation is
appended to FAKE_DOCKER_LOG as one JSON line with its arguments and the names of
any DOCKER_* variables it received. Created and removed objects are written back
to the scenario, so a run sees its own changes. Not-found errors use the real
daemon's wording. Nothing here contacts an engine.
"""
import json
import os
import sys


def emit(value):
    sys.stdout.write(value)
    sys.exit(0)


def fail(message, code=1):
    sys.stderr.write(message + "\n")
    sys.exit(code)


def option(argv, name):
    for index, item in enumerate(argv):
        if item == name and index + 1 < len(argv):
            return argv[index + 1]
        if item.startswith(name + "="):
            return item.split("=", 1)[1]
    return None


def label_filter(argv):
    selected = []
    for index, item in enumerate(argv):
        if item == "--filter" and argv[index + 1].startswith("label="):
            key, _, value = argv[index + 1][len("label="):].partition("=")
            selected.append((key, value))
    return selected


def missing(kind, name):
    """The daemon's not-found wording for each object kind (Docker 29)."""
    if kind == "network":
        return f"Error response from daemon: network {name} not found"
    if kind == "volume":
        return f"Error response from daemon: get {name}: no such volume"
    return f"Error response from daemon: No such {kind}: {name}"


def save(scenario):
    path = os.environ["FAKE_DOCKER_SCENARIO"]
    with open(path + ".new", "w") as out:
        out.write(json.dumps(scenario))
    os.replace(path + ".new", path)


def prefixed(name, table):
    """The message for the first key of `table` that `name` starts with, or None."""
    return next((message for prefix, message in (table or {}).items() if name.startswith(prefix)), None)


def container_view(entry):
    network = entry.get("Network")
    return {"Id": entry["Id"], "Name": "/" + entry.get("Names", entry["Id"]),
            "State": {"Status": entry.get("State", "running")},
            "Config": {"Labels": entry.get("Labels") or {}},
            "HostConfig": {"PublishAllPorts": False, "PortBindings": {}},
            "NetworkSettings": {"Ports": {},
                                "Networks": {network: {"IPAddress": entry.get("IP", "")}} if network else {}},
            "Mounts": []}


def label_arg(argv):
    key, _, value = (option(argv, "--label") or "").partition("=")
    return {key: value} if key else {}


def matches(entry, filters, scenario):
    if scenario.get("misbehave_filter"):
        return True
    labels = entry.get("Labels") or {}
    return all(labels.get(key) == value for key, value in filters)


def main():
    scenario = json.loads(open(os.environ["FAKE_DOCKER_SCENARIO"]).read())
    argv = sys.argv[1:]
    with open(os.environ["FAKE_DOCKER_LOG"], "a") as log:
        log.write(json.dumps({"argv": argv,
                              "docker_env": sorted(k for k in os.environ if k.startswith("DOCKER_"))}) + "\n")
    host = None
    if argv[:1] == ["--host"]:
        host, argv = argv[1], argv[2:]
    if argv[:2] == ["context", "inspect"]:
        name = argv[2]
        endpoint = scenario.get("contexts", {}).get(name)
        if endpoint is None:
            fail(f"context {name!r} does not exist")
        emit(json.dumps([{"Name": name, "Endpoints": {"docker": {"Host": endpoint}}}]))
    if host is None:
        fail("fake engine requires an explicit --host", 2)
    if scenario.get("server_version") is None:
        fail("Cannot connect to the Docker daemon")
    command = argv[0]
    if command == "version":
        emit(scenario["server_version"] + "\n")
    if command == "info":
        emit(json.dumps(scenario.get("info", {"MemTotal": 6 << 30, "NCPU": 4})) + "\n")
    if argv[:2] == ["image", "inspect"]:
        image = scenario.get("images", {}).get(argv[2])
        if image is None:
            fail(f"No such image: {argv[2]}")
        emit(json.dumps([image]))
    if argv[:2] == ["volume", "inspect"]:
        found = [v for v in scenario.get("volumes", []) if v["Name"] in argv[2:]]
        if len(found) != len(argv[2:]):
            fail("No such volume")
        emit(json.dumps(found))
    kinds = {"network": "networks", "container": "containers", "volume": "volumes"}
    if argv[:1] == ["ps"] or argv[:2] in (["network", "ls"], ["volume", "ls"]):
        kind = "containers" if argv[0] == "ps" else kinds[argv[0]]
        filters = label_filter(argv)
        rows = []
        for entry in scenario.get(kind, []):
            if matches(entry, filters, scenario):
                rows.append(entry.get("Id") or entry.get("Name"))
        emit("".join(row + "\n" for row in rows))
    if argv[0] in kinds and argv[1] == "inspect":
        table = {}
        for entry in scenario.get(kinds[argv[0]], []):
            for key in (entry.get("Id"), entry.get("Name"), entry.get("Names")):
                if key:
                    table[key] = entry
        found = []
        for name in argv[2:]:
            if name in scenario.get("fail_on_inspect", []):
                fail("Error response from daemon: permission denied")
            if name not in table or name in scenario.get("vanish_on_inspect", []):
                fail(scenario.get("inspect_missing_wording", {}).get(name) or missing(argv[0], name))
            entry = dict(table[name])
            if argv[0] == "network":
                entry["IPAM"] = {"Config": [{"Subnet": s} for s in entry.pop("Subnets", [])]}
            if argv[0] == "container":
                entry = container_view(entry)
            found.append(entry)
        emit(json.dumps(found))
    if argv[0] in kinds and argv[1] == "rm":
        names = [item for item in argv[2:] if not item.startswith("-")]
        for name in names:
            if name in scenario.get("vanish_on_rm", []):
                fail(missing(argv[0], name))
            message = prefixed(name, scenario.get("fail_on_rm"))
            if message is not None:
                fail(message)
        kept = [name for name in names if prefixed(name, dict.fromkeys(scenario.get("keep_on_rm", []), ""))
                is not None]
        table = scenario.get(kinds[argv[0]], [])
        scenario[kinds[argv[0]]] = [entry for entry in table
                                    if (entry.get("Id") or entry.get("Name")) not in names
                                    or (entry.get("Id") or entry.get("Name")) in kept]
        save(scenario)
        emit("")
    if argv[:2] == ["network", "create"]:
        if scenario.get("reject_network_create"):
            fail("Error response from daemon: invalid bridge option")
        name = argv[-1]
        options = dict(item.split("=", 1) for index, item in enumerate(argv)
                       if index and argv[index - 1] == "--opt")
        entry = {"Id": f"n-{name}", "Name": name, "Labels": label_arg(argv), "Subnets": [option(argv, "--subnet")],
                 "Internal": "--internal" in argv, "EnableIPv6": False, "Driver": option(argv, "--driver"),
                 "Options": options}
        scenario.setdefault("networks", []).append(entry)
        save(scenario)
        emit(entry["Id"] + "\n")
    if argv[:2] == ["container", "create"]:
        if "--pull=never" not in argv:
            fail("fake engine refuses a create that may pull", 2)
        name = option(argv, "--name")
        networks = {entry["Name"] for entry in scenario.get("networks", [])}
        if option(argv, "--network") not in networks:
            fail(missing("network", option(argv, "--network")))
        if not any(item in scenario.get("images", {}) for item in argv):
            fail("Error response from daemon: No such image")
        entry = {"Id": f"c-{name}", "Names": name, "Labels": label_arg(argv), "State": "created",
                 "Network": option(argv, "--network"), "IP": option(argv, "--ip")}
        scenario.setdefault("containers", []).append(entry)
        save(scenario)
        emit(entry["Id"] + "\n")
    if argv[:2] == ["container", "start"]:
        for entry in scenario.get("containers", []):
            if entry["Id"] == argv[2]:
                entry["State"] = "running"
                save(scenario)
                emit(argv[2] + "\n")
        fail(missing("container", argv[2]))
    if command == "exec":
        return execute(argv[1], argv[2:], scenario)
    if command == "run":
        mount = option(argv, "--mount") or ""
        source = dict(part.split("=", 1) for part in mount.split(",") if "=" in part).get("src")
        if source in scenario.get("artifact_check_fails", []):
            fail("the tree differs from framework-tree.sha256")
        digest = scenario.get("artifact_sha256", {}).get(source)
        if digest is None:
            fail("manifest missing", 3)
        emit(f"{digest}\n")
    fail(f"fake engine does not implement {argv!r}", 2)


def execute(name, command, scenario):
    """Answer the isolation check's commands inside a fixture container."""
    entry = next((c for c in scenario.get("containers", []) if name in (c["Id"], c.get("Names"))), None)
    if entry is None or entry.get("State") != "running":
        fail(f"Error response from daemon: container {name} is not running")
    if command == ["cat", "/proc/net/route"]:
        emit("Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n"
             "eth0\t00F91EAC\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n")
    if command == ["cat", "/proc/net/ipv6_route"]:
        emit("00000000000000000000000000000001 80 00000000000000000000000000000000 00 "
             "00000000000000000000000000000000 00000000 00000001 00000000 00200001       lo\n")
    if "psql" in command:
        server = option(command, "-h")
        if server == "192.0.2.1":
            fail(f'psql: error: connection to server at "{server}", port 5432 failed: Network is unreachable', 2)
        primary = next((c for c in scenario.get("containers", []) if c.get("IP") == server
                        and c.get("State") == "running"), None)
        if primary is None:
            fail("psql: error: connection refused", 2)
        emit(f"{server}|{entry.get('IP')}|{scenario.get('pg_version', '16.16 (fake)')}|framework-private-socket\n")
    fail(f"fake engine does not implement exec {command!r}", 2)


if __name__ == "__main__":
    main()
