"""Exercise the release account listener against an owned durable database."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass, field
import hashlib
import json
from math import ceil
import os
from pathlib import Path
import platform
import re
import secrets
import select
import signal
import subprocess
from threading import Barrier
from time import monotonic, perf_counter_ns, process_time, sleep

from http_scaling.measure import listener_threads
import test_account_catalog as catalog
import test_account_wire as wire


@dataclass
class Listener:
    port: int
    pid: int
    usage: dict = field(default_factory=dict)


def stop_listener(process):
    try:
        os.kill(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    deadline = monotonic() + 5
    while True:
        pid, status, usage = os.wait4(process.pid, os.WNOHANG)
        if pid:
            process.returncode = os.waitstatus_to_exitcode(status)
            if process.returncode not in (0, -signal.SIGTERM):
                raise RuntimeError("Benchmark listener exited unexpectedly")
            return usage
        if monotonic() >= deadline:
            os.kill(process.pid, signal.SIGKILL)
            _, status, _ = os.wait4(process.pid, 0)
            process.returncode = os.waitstatus_to_exitcode(status)
            raise RuntimeError("Benchmark listener stop deadline")
        sleep(.01)


@contextmanager
def owned_listener(demo, env, domains, observed):
    with subprocess.Popen([demo, "serve", "--accounts", "--port", "0", f"--http-domains={domains}"], env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        usage = {}
        try:
            if not select.select([process.stdout], [], [], 15)[0]:
                raise RuntimeError("Missing benchmark listener readiness")
            match = re.fullmatch(rb"LISTENING 127\.0\.0\.1:([0-9]+)\n", process.stdout.readline())
            if not match:
                raise RuntimeError("Invalid benchmark listener readiness")
            yield Listener(int(match[1]), process.pid, usage)
        finally:
            observed_usage = stop_listener(process)
            if observed:
                tail = re.fullmatch(rb"SERVING_ALLOCATED_BYTES ([0-9]+)\n", process.stdout.read())
                assert process.returncode == 0 and tail, "serving domains did not report after joining"
                usage["serving_allocated_bytes"] = int(tail[1])
                assert usage["serving_allocated_bytes"] > 0
            assert observed_usage.ru_maxrss > 0, "listener kernel RSS high-water mark unavailable"
            rss_scale = 1 if platform.system() == "Darwin" else 1024
            usage.update(listener_lifetime_user_cpu_seconds=round(observed_usage.ru_utime, 4),
                         listener_lifetime_system_cpu_seconds=round(observed_usage.ru_stime, 4),
                         listener_lifetime_peak_rss_bytes=observed_usage.ru_maxrss * rss_scale)


def listener_cpu(pid):
    if platform.system() == "Linux":
        # Linux starts the numeric fields after the parenthesized process name.
        fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        ticks = int(fields[11]) + int(fields[12])
        return ticks / os.sysconf("SC_CLK_TCK")
    value = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "time="],
                                    text=True, timeout=5, stderr=subprocess.DEVNULL).strip()
    result = re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)", value)
    if not result:
        raise RuntimeError("Could not read benchmark listener CPU")
    days, hours, minutes, seconds = result.groups()
    return 86400 * int(days or 0) + 3600 * int(hours or 0) + 60 * int(minutes) + float(seconds)


def login(port, email, password):
    anonymous = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    form = wire.Form(wire.clean(wire.request(port, "GET", "/login", pair=anonymous), 200))
    assert form.forms == [("post", "/login")]
    assert dict(form.fields) == {"_token": anonymous["csrf"], "email": "", "password": ""}
    started = perf_counter_ns()
    active = wire.pair_redirect(wire.request(
        port, "POST", "/login", pair=anonymous,
        form={"email": email, "password": password, "_token": anonymous["csrf"]},
    ), "/account")
    assert all(active[key] != anonymous[key] for key in active)
    return active, (perf_counter_ns() - started) / 1e6


def read_account(port, active, expected):
    started = perf_counter_ns()
    try:
        status, _, body = wire.request(port, "GET", "/account", pair=active)
    except Exception as exc:
        # Client/parser exception text can include untrusted response data.
        return None, type(exc).__name__
    if status == 503 and body == b"Service unavailable":
        return None, "service_unavailable"
    if status != 200:
        return None, f"HTTP {status}"
    if body != expected:
        return None, "body mismatch"
    return perf_counter_ns() - started, None


def percentile(sorted_samples, fraction):
    return round(sorted_samples[ceil(len(sorted_samples) * fraction) - 1], 3) if sorted_samples else None


def run_batch(pool, listener, clients, count, *, measure_cpu=False, overload=False):
    concurrency = len(clients)
    each, remainder = divmod(count, concurrency)
    ready = Barrier(concurrency)

    def client_run(index):
        active, expected = clients[index]
        ready.wait(timeout=10)
        return [read_account(listener.port, active, expected)
                for _ in range(each + int(index < remainder))]

    cpu_start = listener_cpu(listener.pid) if measure_cpu else None
    client_cpu_start = process_time()
    started = perf_counter_ns()
    samples = [sample for client in pool.map(client_run, range(concurrency)) for sample in client]
    elapsed = (perf_counter_ns() - started) / 1e9
    client_cpu = process_time() - client_cpu_start
    cpu = listener_cpu(listener.pid) - cpu_start if measure_cpu else None
    timings = sorted(latency / 1e6 for latency, error in samples if error is None)
    errors = Counter(error for _, error in samples if error is not None)
    refused = errors.pop("service_unavailable", 0) if overload else 0
    return dict(requests=count, successes=len(timings), overload_refusals=refused, errors=dict(errors),
                elapsed_seconds=round(elapsed, 4),
                successful_requests_per_second=round(len(timings) / elapsed, 2),
                p50_ms=percentile(timings, .50), p95_ms=percentile(timings, .95),
                client_cpu_seconds=round(client_cpu, 4),
                listener_measured_cpu_seconds=round(cpu, 4) if cpu is not None else None)


def host_cpu():
    try:
        return subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"],
                                       text=True, stderr=subprocess.DEVNULL).strip()
    except (FileNotFoundError, subprocess.CalledProcessError):
        return platform.processor() or platform.machine()


def prepare_clients(demo, setup, count, domains):
    env, email, password = wire.owned_setup(demo, setup, "bench-00@example.test")
    credentials = [(email, password)]
    for index in range(1, count):
        email = f"bench-{index:02d}@example.test"
        password = secrets.token_urlsafe(32)
        assert catalog.setup(email, password.encode())[0] == 0, "owned account setup failed"
        credentials.append((email, password))
    clients = []
    logins = []
    for index, domain_count in enumerate(domains):
        group = credentials[index * count // len(domains):(index + 1) * count // len(domains)]
        with wire.server("--accounts", "--port", "0", f"--http-domains={domain_count}", env=env, exe=demo) as port:
            assert wire.clean(wire.request(port, "GET", "/account"), 403) == b"Forbidden"
            batch = [login(port, email, password) for email, password in group]
            logins.extend(batch)
            times = [round(ms, 3) for _, ms in batch]
            print(json.dumps({"stage": "login_post_setup", "domains": domain_count, "count": len(times),
                              "status": 303, "sequential_latency_ms": times}), flush=True)
    pairs = [pair for pair, _ in logins]
    assert all(len({pair[key] for pair in pairs}) == count for key in ("session", "csrf"))
    secrets_for_all = [value for credential in credentials for value in credential]
    secrets_for_all += [pair["session"] for pair in pairs]
    with wire.server("--accounts", "--port", "0", env=env, exe=demo) as port:
        for pair in pairs:
            raw = wire.capture(port, "GET", "/account", pair=pair)
            forbidden = secrets_for_all + [other["csrf"] for other in pairs if other is not pair]
            wire.check_account_page(raw, pair["csrf"], forbidden)
            expected = wire.response(raw)[2]
            assert b"You are signed in." in expected, "missing account page text"
            clients.append((pair, expected))
    stored = catalog.psql("ADMIN", """
        SELECT a.email_key, s.session_digest, s.csrf_digest
        FROM fw_accounts a JOIN fw_sessions s ON s.account_id=a.id
        WHERE a.active ORDER BY a.email_key
        """).splitlines()
    expected = ["|".join((email, *wire.digests(pair)))
                for (email, _), pair in zip(credentials, pairs, strict=True)]
    assert stored == expected and wire.occupancy() == f"{count}|{count}", "session-to-account binding mismatch"
    return env, clients


def logout_all(demo, env, clients):
    with wire.server("--accounts", "--port", "0", env=env, exe=demo) as port:
        first, first_expected = clients[0]
        if len(clients) > 1:
            other, other_expected = clients[1]
            denied = wire.request(port, "POST", "/logout", pair=first, form={"_token": other["csrf"]})
            assert wire.clean(denied, 403) == b"Forbidden"
            assert read_account(port, first, first_expected)[1] is None
            assert read_account(port, other, other_expected)[1] is None
        for index, (pair, expected) in enumerate(clients):
            if index:
                assert read_account(port, pair, expected)[1] is None
            wire.pair_redirect(wire.request(
                port, "POST", "/logout", pair=pair, form={"_token": pair["csrf"]}),
                "/login", clear=True)
            assert wire.clean(wire.request(port, "GET", "/account", pair=pair), 403) == b"Forbidden"
    assert wire.occupancy() == "0|0", "logout did not clear the owned session gate"
    print(json.dumps({"stage": "logout_control", "logout_confirmed": len(clients),
                      "cross_session_csrf_denied": len(clients) > 1}), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("demo", type=Path)
    parser.add_argument("setup", type=Path)
    parser.add_argument("--concurrency", type=int, nargs="+", default=[1, 4, 8])
    parser.add_argument("--requests", type=int, default=600)
    parser.add_argument("--warmup", type=int, default=60)
    parser.add_argument("--layout", choices=["both", "shared", "independent"], default="both")
    parser.add_argument("--independent-first", action="store_true")
    parser.add_argument("--domains", type=int, nargs="+", choices=range(1, 5), default=[1])
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--overload-concurrency", type=int, help="additional shared-session 503 control")
    parser.add_argument("--observed-listener", type=Path)
    parser.add_argument("--quiet-window-confirmed", action="store_true")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    if args.rounds > 1 and not args.quiet_window_confirmed:
        parser.error("coordinate the quiet window before repeated scaling timings")
    if args.overload_concurrency is not None and not 1 <= args.overload_concurrency <= min(args.warmup, args.requests):
        parser.error("overload concurrency must fit warmup and measured counts")
    if any(not 1 <= concurrency <= min(args.warmup, args.requests) for concurrency in args.concurrency):
        parser.error("Each concurrency must be positive and fit both warmup and measured sample counts.")
    count = 1 if args.layout == "shared" else max(args.concurrency)
    if len(args.domains) > 1:
        count = max(count, 3 * len(args.domains))
    if count > 12:
        parser.error("The owned fixture admits up to 12 logins per peer window.")
    if platform.system() not in ("Darwin", "Linux"):
        parser.error("Listener CPU/RSS measurement requires Darwin or Linux.")

    catalog.require_owned_environment()
    version, fsync, synchronous_commit = catalog.psql(
        "ADMIN", "SELECT current_setting('server_version'), current_setting('fsync'), "
        "current_setting('synchronous_commit');").split("|")
    if (fsync, synchronous_commit) != ("on", "on"):
        parser.error("Run using with_postgres.py --fsync and synchronous_commit=on.")
    print(json.dumps({"host": platform.platform(), "cpu": host_cpu(), "postgres": version,
                      "fsync": fsync, "synchronous_commit": synchronous_commit}), flush=True)

    demo = args.demo.resolve(strict=True)
    catalog.cli("inspect", executable=demo)
    listener_binary = args.observed_listener.resolve(strict=True) if args.observed_listener else demo
    files = {"demo": demo, "listener": listener_binary, "setup": args.setup.resolve(strict=True),
             "driver": Path(__file__), "wire_client": Path(wire.__file__)}
    def hashes():
        return {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in files.items()}
    frozen = hashes()
    print(json.dumps({"stage": "metadata", "sha256": frozen, "domains": args.domains, "rounds": args.rounds,
                      "quiet_window_confirmed": args.quiet_window_confirmed}), flush=True)
    env, clients = prepare_clients(demo, args.setup.resolve(strict=True), count, args.domains)
    layouts = ["shared", "independent"] if args.layout == "both" else [args.layout]
    if args.independent_first:
        layouts.reverse()
    failed = False
    try:
        cases = [(n, layout, False) for n in args.concurrency for layout in layouts]
        if args.overload_concurrency:
            cases.append((args.overload_concurrency, "shared", True))
        for round_index in range(args.rounds):
            offset = round_index % len(args.domains)
            order = args.domains[offset:] + args.domains[:offset]
            for concurrency, layout, overload in cases:
                assigned = clients[:concurrency] if layout == "independent" else [clients[0]] * concurrency
                for domains in order:
                    with owned_listener(listener_binary, env, domains, bool(args.observed_listener)) as listener:
                        with ThreadPoolExecutor(max_workers=concurrency) as pool:
                            warmup = run_batch(pool, listener, assigned, args.warmup, overload=overload)
                            listener.usage["listener_threads_after_warmup"] = listener_threads(listener.pid)
                            measured = run_batch(pool, listener, assigned, args.requests, measure_cpu=True,
                                                 overload=overload)
                    print(json.dumps({"stage": "authenticated_account_get", "layout": layout, "domains": domains,
                                      "round": round_index + 1, "overload_control": overload, "concurrency": concurrency,
                                      "warmup": warmup, **measured, **listener.usage}), flush=True)
                    failed |= bool(warmup["errors"] or measured["errors"] or not measured["successes"])
    finally:
        logout_all(demo, env, clients)
    assert hashes() == frozen, "benchmark input changed"
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
