"""Exercise request provider lifetimes through a loopback application."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import http.client
import os
import re
from pathlib import Path
import select
import shutil
import socket
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def verify(executable, cwd=None, env=None):
    env = dict(os.environ if env is None else env, FRAMEWORK_ENV="test")
    with subprocess.Popen([executable], cwd=cwd, env=env, bufsize=0,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          stdin=subprocess.PIPE) as child:
        try:
            def ready_line():
                assert select.select([child.stdout], [], [], 7)[0], "listener startup timed out"
                return child.stdout.readline().decode().strip()

            assert ready_line() == "boot application"
            prefix = ready_line()
            assert prefix.startswith("LISTENING "), prefix
            port = int(prefix.removeprefix("LISTENING "))

            def request(path, headers=None):
                client = http.client.HTTPConnection("127.0.0.1", port, timeout=6)
                try:
                    client.request("GET", path, headers=headers or {})
                    response = client.getresponse()
                    return response.status, response.read().decode()
                finally:
                    client.close()

            assert request("/once") == (200, "installed 1")
            assert request("/once") == (200, "installed 1")
            with ThreadPoolExecutor(2) as workers:
                assert list(workers.map(request, ["/pair", "/pair"])) == [(200, "installed 1")] * 2
            supplied = "1234567890abcdef" * 2
            headers = {"traceparent": f"00-{supplied}-0123456789abcdef-01",
                       "X-Request-ID": supplied, "baggage": "secret=sentinel",
                       "Cookie": "session=sentinel"}
            with ThreadPoolExecutor(2) as workers:
                traces = list(workers.map(lambda _: request("/trace", headers), range(2)))
            assert all(status == 200 and re.fullmatch(r"[0-9a-f]{32}", trace) and
                       trace not in (supplied, "0" * 32) for status, trace in traces), traces
            assert traces[0] != traces[1], traces
            assert request("/paged?page=bad")[0] == 422
            assert request("/refuse") == (503, "Service unavailable")
            assert request("/fail") == (500, "Internal server error")
            assert request("/cancel")[0] == 408
            status, after = request("/trace", headers)
            assert status == 200 and re.fullmatch(r"[0-9a-f]{32}", after)
            assert after not in [trace for _, trace in traces]
            assert request("/once") == (200, "installed 1")
            status, bounded = request("/bounded", headers)
            assert status == 200 and re.fullmatch(r"[0-9a-f]{32}", bounded)
            with socket.create_connection(("127.0.0.1", port), timeout=4) as pending:
                pending.sendall(f"GET /shutdown HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
                events = []
                while "shutdown request active" not in events:
                    events.append(ready_line())
                out, errors = child.communicate(b"STOP\n", timeout=8)
            assert child.returncode == 0, errors
            events += out.decode().splitlines()
            assert "sentinel" not in "\n".join(events) and b"sentinel" not in errors
            logs = [dict(field.split("=", 1) for field in line.removeprefix("LOG ").split())
                    for line in events if line.startswith("LOG ")]
            assert all(log.get("source") == "http" and log.get("trace_id") != supplied and
                       re.fullmatch(r"[0-9a-f]{32}", log["trace_id"]) for log in logs), logs
            for _, trace in traces + [(status, after)]:
                matched = [log for log in logs if log["trace_id"] == trace]
                assert [log["event"] for log in matched] == ["started", "application", "returned"], matched
            limited = [log for log in logs if log["trace_id"] == bounded]
            assert [log["event"] for log in limited] == ["started"] + ["application"] * 14 + ["returned"]
            assert all(log.get("marker") == "checkpoint" for log in limited[1:-1])
            for outcome in ("failed", "timed_out", "cancelled"):
                logged = [log for log in logs if log["event"] == outcome]
                assert len(logged) == 1, (outcome, logs)
                assert {"source": "http", "event": "started", "trace_id": logged[0]["trace_id"]} in logs
            assert all(set(log) == ({"source", "event", "trace_id", "marker", "level"}
                                    if log["event"] == "application" else {"source", "event", "trace_id"})
                       for log in logs)
            assert events.count("revoked once") == 3, events
            assert events.count("boot once") == events.count("release once") == 3, events
            named = {"boot before-once", "boot once", "revoked once", "release once", "release before-once"}
            assert [event for event in events if event in named] == [
                "boot before-once", "boot once", "revoked once", "release once", "release before-once"
            ] * 3, events
            assert events.count("boot pair") == events.count("release pair") == 2, events
            assert "boot paged" not in events
            assert events.index("boot refused-first") < events.index("release refused-first")
            times = [events.index(event) for event in
                     ["boot cancel","use cancel","drain cancel","release cancel","release application"]]
            assert times == sorted(times) and events[-1] == "release application", events
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
    print("Provider startup, cancellation, request isolation and deterministic release passed over loopback.")


def installed(profile):
    packages = ["framework-core", "framework-view", "framework-http", "framework-policy"]
    env = dict(os.environ)
    env.pop("DUNE_BUILD_DIR", None)
    env.pop("OCAMLPATH", None)
    with tempfile.TemporaryDirectory(prefix="fw-lifecycle-consumer-") as tmp:
        app = Path(tmp).resolve()
        stage = app / "stage"
        with tempfile.TemporaryDirectory(prefix=".lifecycle-build-", dir=ROOT) as build:
            options = ["--root", ".", "--build-dir", Path(build).name, "--profile", profile]
            subprocess.run(["dune", "build", *options, "-j", "3", *[p + ".install" for p in packages]],
                           check=True, cwd=ROOT, env=env, timeout=120)
            subprocess.run(["dune", "install", *options, "--prefix", stage, *packages],
                           check=True, cwd=ROOT, env=env, timeout=120)
        env["OCAMLPATH"] = str(stage / "lib")
        shutil.copyfile(Path(__file__).with_name("consumer.ml"), app / "consumer.ml")
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (app / "dune").write_text(
            "(executable (name consumer) (modules consumer) "
            "(libraries framework-core framework-http framework-http.bootstrap eio eio_main))\n"
            "(library (name ordinary_checks) (wrapped false) (modules allowed forbidden raw_sink_io ambient_io) "
            "(libraries framework-core framework-http) (flags (:standard -w +8+74 -warn-error +8+74)))\n")
        (app / "allowed.ml").write_text(
            "let mark () = Option.map (fun log -> Framework_core.Scoped_log.emit log Info Checkpoint) "
            "(Framework_http.Http.request_logger ())\n")
        (app / "forbidden.ml").write_text(
            "module Adapter = struct include Framework_core.Scoped_log.Adapter end\n"
            "let inject = Adapter.sink\n")
        (app / "raw_sink_io.ml").write_text("let open_sink = open_out\n")
        (app / "ambient_io.ml").write_text("let write = print_endline\n")
        subprocess.run(["dune", "build", "--profile", profile, "consumer.exe", "ordinary_checks.cma"],
                       check=True, cwd=app, env=env, timeout=120)
        build = app / "_build/default"
        artifacts = build / ".ordinary_checks.objs/byte"
        policy = stage / "bin/framework-policy"
        subprocess.run([policy, "--build-root", build, artifacts / "allowed.cmt"],
                       check=True, cwd=app, env=env, timeout=30)
        for source, rule in [("forbidden", "restricted-module"), ("raw_sink_io", "restricted-value"),
                             ("ambient_io", "restricted-value")]:
            result = subprocess.run([policy, "--build-root", build, artifacts / f"{source}.cmt"],
                                    cwd=app, env=env, capture_output=True, text=True, timeout=30)
            assert result.returncode == 1 and rule in result.stderr, result.stderr
        verify(app / "_build/default/consumer.exe", app, env)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--profile", choices=("dev", "release"))
    modes.add_argument("--fixture", type=Path)
    options = parser.parse_args()
    if options.profile:
        installed(options.profile)
    else:
        verify(options.fixture.resolve())
