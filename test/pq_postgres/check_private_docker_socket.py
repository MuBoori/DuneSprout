"""Check local, offline container networking for a disposable PostgreSQL pair.

This is a plain PostgreSQL connectivity and isolation check using an already
cached image, named by its exact ID. The engine context and socket come from
test/pq_containers/engine.py (--context, FRAMEWORK_CONTAINER_CONTEXT, colima).
The final line is a PASS line, `SKIPPED container-hosts: <reason>` or
`FAILED container-hosts: <reason>`; a skip exits 1 under
FRAMEWORK_CONTAINER_HOSTS=required, and a failure (including any error in the
check itself, `isolation_check_failed`) exits 1 in every mode. A PASS made with
FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1 on an ownership-disabled mount ends with
`residual=noowners-socket`.
"""
import argparse
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pq_containers"))
import engine as engine_module  # noqa: E402
import preflight  # noqa: E402

SUBNET = "172.30.249.0/24"
PRIMARY_IP = "172.30.249.10"
CLIENT_IP = "172.30.249.11"
LABEL = "framework.fixture.private-socket"


def require(condition, description):
    if not condition:
        raise RuntimeError(description)


def check_endpoint(engine, name, network, address, token):
    entry = engine.inspect("container", name)[0]
    networking = entry["NetworkSettings"]
    require(entry["Config"]["Labels"][LABEL] == token, "unexpected fixture owner")
    require(not entry["HostConfig"]["PublishAllPorts"], "fixture requested automatic publication")
    require(not entry["HostConfig"]["PortBindings"], "fixture requested a published port")
    require(not any(networking["Ports"].values()), "fixture has a published port")
    require(set(networking["Networks"]) == {network}, "fixture joined an unexpected network")
    require(networking["Networks"][network]["IPAddress"] == address, "wrong endpoint address")
    ipv4 = engine.output("exec", name, "cat", "/proc/net/route").splitlines()[1:]
    ipv6 = engine.output("exec", name, "cat", "/proc/net/ipv6_route").splitlines()
    require(ipv4 and all(row.split()[1] != "00000000" for row in ipv4), "IPv4 default route present")
    require(all(row.split()[0:2] != ["0" * 32, "00"] or row.split()[-1] == "lo"
                for row in ipv6), "IPv6 default route present")


def run(engine, image_id, expect_major):
    image = engine.image(image_id)
    config = image.get("Config") or {}
    # Back every declared volume and the data directory with tmpfs so no anonymous volume is created.
    pgdata = next((item.split("=", 1)[1] for item in config.get("Env") or [] if item.startswith("PGDATA=")),
                  "/var/lib/postgresql/data")
    scratch = sorted({"/var/lib/postgresql", pgdata, *(config.get("Volumes") or {})})
    tmpfs = [item for path in scratch for item in ("--tmpfs", f"{path}:rw,size=192m")]

    before = engine.inventory()
    token = engine_module.new_label()[1]
    network = f"framework-private-pq-{token[:12]}"
    primary = f"{network}-primary"
    client = f"{network}-client"
    try:
        network_id = engine.output(
            "network", "create", "--driver", "bridge", "--internal", "--subnet", SUBNET,
            "--opt", "com.docker.network.bridge.gateway_mode_ipv4=isolated",
            "--label", f"{LABEL}={token}", network).strip()
        bridge = engine.inspect("network", network_id)[0]
        require(bridge["Internal"] and not bridge["EnableIPv6"] and bridge["Driver"] == "bridge",
                "expected an internal IPv4-only bridge")
        require(bridge["Options"].get("com.docker.network.bridge.gateway_mode_ipv4") == "isolated",
                "bridge gateway is not isolated")
        for name, address, action in [
            (primary, PRIMARY_IP, ["postgres", "-c", f"listen_addresses={PRIMARY_IP}"]),
            (client, CLIENT_IP, ["sleep", "120"]),
        ]:
            # Temporary trust is used on this owned internal bridge only.
            container_id = engine.output(
                "container", "create", "--pull=never", "--name", name, "--label", f"{LABEL}={token}",
                "--network", network, "--ip", address, "--restart=no", "--pids-limit", "128",
                "--memory", "384m", "--security-opt", "no-new-privileges", *tmpfs,
                "--env", "POSTGRES_HOST_AUTH_METHOD=trust",
                image_id, *action,
            ).strip()
            engine.output("container", "start", container_id)
            check_endpoint(engine, name, network, address, token)
            require(not [m for m in engine.inspect("container", name)[0]["Mounts"] if m["Type"] != "tmpfs"],
                    "fixture has a non-tmpfs mount")

        sql = ("SELECT host(inet_server_addr()) || '|' || host(inet_client_addr())"
               " || '|' || current_setting('server_version') || '|framework-private-socket'")
        deadline = time.monotonic() + 30
        while True:
            answer = engine.run(
                "exec", client, "env", "PGCONNECT_TIMEOUT=1", "psql", "-XAtw", "-h", PRIMARY_IP,
                "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", sql,
                check=False,
            )
            if answer.returncode == 0:
                break
            require(time.monotonic() < deadline, "internal PostgreSQL pair never became ready")
            time.sleep(0.25)

        primary_ip, client_ip, version, marker = answer.stdout.strip().split("|")
        require((primary_ip, client_ip, marker) == (PRIMARY_IP, CLIENT_IP, "framework-private-socket"),
                "wrong SQL peer identities")
        require(version.startswith(f"{expect_major}."), "unexpected socket fixture PostgreSQL version")
        for name in (primary, client):
            # Route checks above ensure the synthetic TEST-NET IP cannot reach an outside socket.
            refused = engine.run(
                "exec", name, "env", "LC_ALL=C", "PGCONNECT_TIMEOUT=1", "psql", "-XAtw",
                "-h", "192.0.2.1", "-U", "postgres", "-d", "postgres", "-c", "SELECT 1",
                check=False,
            )
            require(refused.returncode != 0 and "Network is unreachable" in refused.stderr,
                    "expected kernel rejection on the synthetic unroutable socket")
        # A routing-table lookup only; no packet leaves this host.
        route = engine_module.host_route(PRIMARY_IP)
        require(route["destination"] in (None, "default"), "this host has a specific route to the fixture subnet")
        print(f"Engine context {engine.context} at {engine.endpoint}, image {image_id}")
        if engine.residuals:
            print(f"Residual {','.join(engine.residuals)}: {engine_module.NOOWNERS_STATEMENT}")
        print(f"PostgreSQL {version} SQL over internal bridge {client_ip} -> {primary_ip}")
        print("Bridge is internal, IPv4-only, with isolated gateway mode")
        print("Both containers joined only the owned bridge, with no published ports or default routes")
        print("Linux rejected synthetic outside connections from both endpoints before transmission")
        if route["destination"] is None:
            print(f"Host route lookup for {PRIMARY_IP}: no route (no packet sent)")
        else:
            print(f"Host route lookup for {PRIMARY_IP}: no specific route, only the default route via "
                  f"{route.get('interface', '?')} (no packet sent)")
    finally:
        removed = engine.cleanup(LABEL, token)
    after = engine.inventory()
    require(after == before, "engine inventory changed across the fixture run")
    print(f"Cleanup removed {len(removed['containers'])} containers and {len(removed['networks'])} network "
          f"by label; other containers, networks and volumes unchanged "
          f"({len(after['containers'])}, {len(after['networks'])}, {len(after['volumes'])})")
    print(f"PASS private-docker-isolation postgres {version}{preflight.residual_suffix(engine.residuals)}")
    return 0


def checked(engine, image_id, expect_major):
    """Run the check; any error ends with a closed FAILED line and exit 1."""
    try:
        return run(engine, image_id, expect_major)
    except engine_module.Refused as refused:
        return preflight.refuse(refused)
    except (RuntimeError, OSError, subprocess.SubprocessError, ValueError, LookupError, TypeError) as error:
        print(f"isolation check error: {type(error).__name__}: {error}", file=sys.stderr)
        print("FAILED container-hosts: isolation_check_failed")
        return 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--image", required=True, help="exact local image ID, sha256:<64 hex>")
    parser.add_argument("--expect-major", required=True, type=int)
    parser.add_argument("--context")
    args = parser.parse_args()
    sys.exit(preflight.guarded(lambda engine: checked(engine, args.image, args.expect_major),
                               context=args.context, image=args.image))


if __name__ == "__main__":
    main()
