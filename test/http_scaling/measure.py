"""Response-checked loopback measurements using frozen fixture binaries."""
import argparse
from contextlib import ExitStack, contextmanager
import hashlib
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import platform
import select
import signal
import subprocess
import time

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".audit/http-scaling-20261205"
OCAML_MAX_CONNECTIONS = 128
KEEP_ALIVE_RESPONSES = 16


def cooldown():
    start = time.monotonic()
    while True:
        count = int(subprocess.check_output(["sysctl", "-n", "net.inet.tcp.pcbcount"], text=True))
        if count < 50000:
            return time.monotonic() - start, count
        if time.monotonic() - start > 65:
            raise RuntimeError("TCP sockets did not drain")
        time.sleep(1)


def cpu(pid):
    raw = subprocess.check_output(["ps", "-p", str(pid), "-o", "time="], text=True).strip()
    return sum(float(part) * 60**i for i, part in enumerate(reversed(raw.split(":"))))


def listener_threads(pid):
    """Point-in-time kernel count for this owned, live listener."""
    if platform.system() == "Linux":
        return len(list(Path(f"/proc/{pid}/task").iterdir()))
    listing = subprocess.check_output(["/bin/ps", "-M", "-p", str(pid)], text=True, timeout=5)
    lines = listing.splitlines()
    if len(lines) < 2 or "PID" not in lines[0]:
        raise RuntimeError("missing macOS listener thread observation")
    return len(lines) - 1


@contextmanager
def server(binary, domains, reuse, go, label):
    env = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_") and k not in ("DATABASE_URL", "APP_KEY")}
    env.update(FRAMEWORK_ENV="test", OTEL_SDK_DISABLED="true")
    if go:
        env.update(GOMAXPROCS=str(domains), BENCH_KEEP_ALIVE=str(reuse).lower())
    args = [str(binary), "64"] if go else [str(binary), str(domains), "reuse" if reuse else "close", str(OCAML_MAX_CONNECTIONS)]
    result = {}
    with (WORK / (label + ".stderr")).open("w") as errors:
        child = subprocess.Popen(args, cwd=ROOT / "test/http_scaling/go-app" if go else ROOT,
                                 env=env, stdout=subprocess.PIPE, stderr=errors, text=True)
        try:
            if not select.select([child.stdout], [], [], 15)[0]:
                raise RuntimeError("server startup timed out")
            line = child.stdout.readline().strip()
            if not line.startswith("READY "):
                raise RuntimeError(f"server startup failed: {line}")
            result.update(pid=child.pid, port=int(line.split()[1]))
            yield result
        finally:
            child.send_signal(signal.SIGTERM)
            deadline = time.monotonic() + 8
            while True:
                pid, status, usage = os.wait4(child.pid, os.WNOHANG)
                if pid:
                    break
                if time.monotonic() > deadline:
                    child.kill()
                    os.wait4(child.pid, 0)
                    raise RuntimeError("server shutdown timed out")
                time.sleep(.01)
            child.returncode = os.waitstatus_to_exitcode(status)
            tail = child.stdout.read()
            child.stdout.close()
            if child.returncode != 0:
                raise RuntimeError(f"server exited {child.returncode}")
            result.update(server_lifetime_cpu_seconds=usage.ru_utime + usage.ru_stime,
                          server_peak_rss_mib=usage.ru_maxrss / (1024**2))
            if not go:
                rows = [line[6:] for line in tail.splitlines() if line.startswith("STATS ")]
                if len(rows) != 1:
                    raise RuntimeError("missing server accounting")
                result.update(json.loads(rows[0]))


def expected(case, port):
    path = "/api/json" if case == "json" else "/api/text/63"
    conn = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("GET", path, headers={"Connection": "close", "Accept": "*/*"})
        reply = conn.getresponse()
        body = reply.read()
        if reply.status != 200:
            raise RuntimeError("bad preflight status")
        if case == "json":
            want = {"data": [{"type": "items", "id": str(n), "attributes": {
                "name": "item " + str(n), "active": True, "value": n}} for n in range(1, 17)]}
            if json.loads(body) != want or reply.getheader("Content-Type") != "application/vnd.api+json":
                raise RuntimeError("bad JSON response")
        elif body != b"x" * 128:
            raise RuntimeError("bad text response")
        file = WORK / (case + ".body")
        if file.exists() and file.read_bytes() != body:
            raise RuntimeError("response bytes changed between variants")
        file.write_bytes(body)
        return path, file, len(body)
    finally:
        conn.close()


def load(port, path, body, clients, count, reuse, ports):
    command = [str(WORK / "loadgen-bin"), "-url", f"http://127.0.0.1:{port}{path}",
        "-expected", str(body), "-clients", str(clients), "-duration", "3s", "-requests", str(count),
        "-keep-alive=" + str(reuse).lower(), "-local-port-start", str(ports)]
    out = subprocess.run(command, env=dict(os.environ, GOMAXPROCS="4"), capture_output=True, text=True, timeout=30)
    if out.returncode:
        raise RuntimeError(out.stdout + out.stderr)
    result = json.loads(out.stdout)
    if result["errors"] or result["requests"] != count:
        raise RuntimeError("incomplete successful request count")
    if not reuse and result["connections"] != count:
        raise RuntimeError("reconnect mode reused a connection")
    if reuse and count >= 1000 and not (count / KEEP_ALIVE_RESPONSES <= result["connections"] < count / 4):
        raise RuntimeError("reuse connection counts disagree with the bounded server")
    return result


def sample(variant, domains, reuse, case, clients, requests, label):
    go = variant == "go"
    binary = WORK / {"baseline": "baseline-server", "candidate": "candidate-server", "go": "laravel-go-server"}[variant]
    wait, sockets = cooldown()
    with server(binary, domains, reuse, go, label) as srv:
        path, body, size = expected(case, srv["port"])
        warmup = load(srv["port"], path, body, clients, 1000, reuse, 20000)
        srv["server_threads_after_warmup"] = listener_threads(srv["pid"])
        before = cpu(srv["pid"])
        result = load(srv["port"], path, body, clients, requests, reuse, 22000)
        used = max(0, cpu(srv["pid"]) - before)
    if not go:
        if srv["domains_seen"] != domains or srv["peak_active"] > OCAML_MAX_CONNECTIONS:
            raise RuntimeError("domain/admission accounting mismatch")
        if srv["connections"] != 1 + warmup["connections"] + result["connections"]:
            raise RuntimeError("client/server connection counts differ")
        if srv["managed_allocated_bytes"] is not None:
            result["managed_bytes_per_accounted_request"] = srv["managed_allocated_bytes"] / (requests + 1001)
    return dict(variant=variant, domains=domains, reuse=reuse, case=case,
                cooldown_seconds=wait, sockets_before=sockets, response_bytes=size,
                server_measured_cpu_seconds=used, warmup_requests=1000, **result,
                **{("server_connections" if k == "connections" else k): v
                   for k, v in srv.items() if k not in ("pid", "port")})


@contextmanager
def new_sample_output(path, metadata):
    sidecar = path.with_suffix(".metadata.json")
    with ExitStack() as rollback, path.open("x") as rows:
        rollback.callback(path.unlink)
        with sidecar.open("x") as info:
            rollback.callback(sidecar.unlink)
            json.dump(metadata, info, indent=2)
            info.write("\n")
        # Sampling can fail later. Keep its metadata and any completed rows.
        rollback.pop_all()
        yield rows


def main():
    global WORK
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["allocation", "final", "scaling64", "supported32", "supported64"])
    parser.add_argument("output", type=Path)
    parser.add_argument("--quiet-window-confirmed", action="store_true")
    parser.add_argument("--fixtures", type=Path, default=WORK)
    args = parser.parse_args()
    WORK = args.fixtures.resolve(strict=True)
    if args.mode != "allocation" and not args.quiet_window_confirmed:
        parser.error("coordinate the quiet window before final timing")
    if args.mode == "allocation":
        variants = [("baseline", 1, False), ("baseline", 1, True)]
        rounds, clients, requests = 1, 32, 3000
    elif args.mode == "final":
        variants = [("baseline", 1, False), ("candidate", 1, False),
                    ("baseline", 1, True), ("candidate", 1, True),
                    ("candidate", 2, True), ("candidate", 4, True),
                    ("go", 1, True), ("go", 2, True), ("go", 4, True)]
        rounds, clients, requests = 3, 32, 10000
    else:
        variants = [("candidate", n, True) for n in (1, 2, 4)]
        rounds, clients, requests = 3, (32 if args.mode == "supported32" else 64), 10000
    binary_names = {"baseline": "baseline-server", "candidate": "candidate-server", "go": "laravel-go-server"}
    hashes = {name: hashlib.sha256((WORK / binary_names[name]).read_bytes()).hexdigest() for name, _, _ in variants}
    metadata = dict(platform=platform.platform(), started_unix=time.time(), mode=args.mode,
        quiet_window=args.quiet_window_confirmed, rounds=rounds, clients=clients, requests=requests,
        binary_sha256=hashes, client_sha256=hashlib.sha256((WORK / "loadgen-bin").read_bytes()).hexdigest(),
        allocation_scope=("summed serving domains, after registry construction through serving return; includes preflight, warmup, measurement and drain"
                          if args.mode.startswith("supported") else "legacy single-domain listening callback through shutdown"),
        client_gomaxprocs=4, idle_timeout_seconds=2,
        max_concurrent_connections={name: None if name == "go" else OCAML_MAX_CONNECTIONS for name in hashes},
        max_responses_per_connection={("reuse" if reuse else "close"): (KEEP_ALIVE_RESPONSES if reuse else 1)
                                      for _, _, reuse in variants})
    with new_sample_output(args.output, metadata) as stream:
        for round_id in range(rounds):
            for case in (["text", "json"] if round_id % 2 == 0 else ["json", "text"]):
                order = variants if round_id % 2 == 0 else list(reversed(variants))
                if args.mode.startswith("supported"):
                    offset = round_id % len(variants)
                    order = variants[offset:] + variants[:offset]
                for variant, domains, reuse in order:
                    label = f"{args.output.stem}-r{round_id+1}-{case}-{variant}-d{domains}-reuse{reuse}"
                    row = sample(variant, domains, reuse, case, clients, requests, label)
                    row["round"] = round_id + 1
                    stream.write(json.dumps(row)+"\n"); stream.flush()
                    print(label, round(row["requests_per_second"]), row.get("managed_bytes_per_accounted_request"), flush=True)
    if hashlib.sha256((WORK / "loadgen-bin").read_bytes()).hexdigest() != metadata["client_sha256"]:
        raise RuntimeError("load generator binary changed")
    for name, digest in hashes.items():
        if hashlib.sha256((WORK / binary_names[name]).read_bytes()).hexdigest() != digest:
            raise RuntimeError("server binary changed")


if __name__ == "__main__":
    main()
