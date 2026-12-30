"""Adopt the independently compiled policy in the private supervisor harness."""
from contextlib import ExitStack, contextmanager
import errno
import os
import re
import select
import signal
import socket
import subprocess
import sys
from threading import Event
from unittest.mock import patch

from wal_floor_authority import floor_authority
from wal_stream_fixture import ROLE, until
from wal_supervisor import Receiver, Supervisor


class Policy:
    def __init__(self, child, *, on_retry=None, before_identity=None):
        self.child = child
        self.on_retry = on_retry
        self.before_identity = before_identity
        self.last_admission = None
        self.last_identity = None
        self.retry_seen = Event()
        self.verified = 0

    def request(self, command):
        self.child.stdin.write(command + b"\n")
        self.child.stdin.flush()
        if not select.select([self.child.stdout], [], [], 2)[0]:
            raise RuntimeError("WAL policy decision timed out")
        answer = os.read(self.child.stdout.fileno(), 64)
        if not answer.endswith(b"\n") or answer.count(b"\n") != 1:
            raise RuntimeError("Incomplete or malformed WAL policy decision")
        return answer[:-1]

    def admit(self):
        self.last_admission = self.request(b"admit")
        return self.last_admission == b"admitted"

    def verify(self, wire):
        if not re.fullmatch(rb"[1-9][0-9]{0,19} [1-9][0-9]{0,9}\n", wire):
            raise RuntimeError("Invalid bounded native identity evidence")
        if self.before_identity is not None:
            self.before_identity()
        self.last_identity = self.request(b"identity " + wire[:-1])
        verified = self.last_identity == b"verified"
        if verified:
            self.verified += 1
        return verified

    def retry_transport(self):
        answer = self.request(b"connect_refused")
        if answer == b"exhausted":
            return None
        delay = re.fullmatch(rb"retry (200|400)", answer)
        if not delay:
            raise RuntimeError("Missing bounded reconnect decision")
        if self.on_retry is not None:
            self.on_retry()
        self.retry_seen.set()
        return int(delay[1]) / 1000

    def unknown(self):
        if self.request(b"unknown") != b"inspect":
            raise RuntimeError("An ambiguous end was not terminal")


@contextmanager
def owned_policy(command, env, *, timeout=4):
    child = subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        yield child
    finally:
        try:
            child.stdin.close()
        except BrokenPipeError:
            pass
        try:
            result = child.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            child.terminate()
            try:
                child.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(timeout=timeout)
            raise RuntimeError("Standalone WAL policy exceeded its shutdown deadline") from None
        finally:
            child.stdout.close()
        if result != 0:
            raise RuntimeError("Standalone WAL policy did not shut down cleanly")


def cleanup_controls(env):
    prefix = "import os, signal; os.write(1, b'admit'); signal.pause()"
    try:
        with owned_policy([sys.executable, "-c", prefix], env, timeout=0.3) as partial:
            try:
                Policy(partial).request(b"admit")
            except RuntimeError as err:
                if str(err) != "Incomplete or malformed WAL policy decision" or partial.poll() is not None:
                    raise
            else:
                raise RuntimeError("Partial policy output was accepted")
    except RuntimeError as err:
        if str(err) != "Standalone WAL policy exceeded its shutdown deadline" or partial.returncode != -signal.SIGTERM:
            raise
    else:
        raise RuntimeError("Partial child was expected to need explicit termination")

    stalled = ("import os, signal; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
               "os.write(1, b'ready\\n'); signal.pause()")
    try:
        with owned_policy([sys.executable, "-c", stalled], env, timeout=0.3) as stuck:
            if not select.select([stuck.stdout], [], [], 2)[0] or os.read(stuck.stdout.fileno(), 6) != b"ready\n":
                raise RuntimeError("Nonresponsive child was not ready")
    except RuntimeError as err:
        if str(err) != "Standalone WAL policy exceeded its shutdown deadline" or stuck.returncode != -signal.SIGKILL:
            raise
    else:
        raise RuntimeError("Nonresponsive child was expected to need forced termination")

    class Admitted:
        def admit(self):
            return True

    read_fd, write_fd = os.pipe()
    with patch("wal_supervisor.os.pipe", side_effect=[(read_fd, write_fd), OSError(errno.EMFILE, "fixture limit")]):
        supervisor = Supervisor(None, (), lambda: 2, env, policy=Admitted())
        try:
            supervisor.run_child(None, None, float("inf"))
        except OSError as err:
            if err.errno != errno.EMFILE:
                raise
        else:
            raise RuntimeError("Second pipe allocation unexpectedly succeeded")
    for fd in (read_fd, write_fd):
        try:
            os.fstat(fd)
        except OSError as err:
            if err.errno != errno.EBADF:
                raise
        else:
            os.close(fd)
            raise RuntimeError("First pipe leaked after second pipe allocation failed")


def scenario(consumer, physical_bundle, digest, sql_bundle, sql_digest, *, measure_replay=False, installed_relay=None):
    def exercise_with_authority(authority, other_system, work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        endpoint = local_relay / ".s.PGSQL.5432"
        relay = (installed_relay or work / "wal-bound-supervised", physical_bundle, digest, system, timeline)
        if installed_relay is not None:
            relay += (ROLE,)

        @contextmanager
        def policy(*, expected_system=system, on_retry=None, before_identity=None,
                   store=authority):
            command = [consumer, local_relay, physical_bundle, digest, sql_bundle,
                       sql_digest, expected_system, timeline]
            with owned_policy(command, store.env(env)) as child:
                yield Policy(child, on_retry=on_retry, before_identity=before_identity)

        def start_primary():
            call([pg / "pg_ctl", "-D", work / "db", "-l", "server.log", "-w", "start"], timeout=20)

        def start_standby():
            call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)

        def tcp_count():
            return (work / "server.log").read_bytes().count(b"connection received: host=127.0.0.1")

        def replication_commands(command):
            return (work / "server.log").read_bytes().count(b"received replication command: " + command)

        def copy_requests():
            return replication_commands(b"START_REPLICATION")

        def stop_standby():
            if (standby / "postmaster.pid").exists():
                call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)

        if installed_relay is not None:
            before = tcp_count()
            relay_socket, peer_socket = socket.socketpair()
            with relay_socket, peer_socket, ExitStack() as pipes:
                launch_read, launch_write = os.pipe()
                pipes.callback(os.close, launch_read)
                os.close(launch_write)
                proof_read, proof_write = os.pipe()
                pipes.callback(os.close, proof_read)
                pipes.callback(os.close, proof_write)
                command = [*relay, str(os.getpid()), str(launch_read), "1", "7", str(proof_read)]
                result = subprocess.run(command, stdin=relay_socket, pass_fds=(launch_read, proof_read),
                                        env=env, capture_output=True, timeout=4)
                if ((result.returncode, result.stdout, result.stderr)
                        != (2, b"", b"supervision_grant_refused\n") or tcp_count() != before):
                    raise RuntimeError("Installed relay opened TCP without its inherited launch grant")

        # A refused connect from the purpose-bound child is the only native
        # exit code admitted to the retry state. Start the primary afterwards.
        primary_sql("ALTER SYSTEM SET log_replication_commands = 'on'")
        call([pg / "pg_ctl", "-D", work / "db", "-m", "fast", "-w", "stop"], timeout=20)
        try:
            with policy() as typed:
                with Supervisor(endpoint, relay, Receiver(standby, env), env, policy=typed).own() as owned:
                    start_standby()
                    if not typed.retry_seen.wait(12):
                        raise RuntimeError("Confirmed refused TCP connect did not consume the typed retry budget")
                    start_primary()
                    sender = until(active_replication, "Typed supervisor did not admit the verified physical stream")
                    first = committed(2, "typed receiver")
                    until(lambda: sent_replayed(first), "Verified stream did not carry committed WAL")
                    if standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=2") != "typed receiver":
                        raise RuntimeError("Standby did not observe typed stream data")
                    if measure_replay:
                        from wal_replay_benchmark import measure, report
                        samples = measure(primary_sql, standby_sql)
                        if active_replication() != sender:
                            raise RuntimeError("WAL benchmark changed sender during measurement")
                        report(samples)
                    if typed.verified != 1 or len(owned.snapshot()) != 2 or copy_requests() != 1:
                        raise RuntimeError("CopyBoth escaped fresh typed identity or retry accounting")
                    if not sender.isdecimal() or primary_sql(f"SELECT pg_terminate_backend({sender}, 5000)") != "t":
                        raise RuntimeError("Failed to terminate verified sender")
                    if not owned.finished.wait(12) or owned.outcome != "policy_stopped":
                        raise RuntimeError("Ambiguous active-stream end was retried")
                    if len(owned.snapshot()) != 2:
                        raise RuntimeError("Ambiguous active-stream end opened another attempt")
        finally:
            if not (work / "db/postmaster.pid").exists():
                start_primary()
            stop_standby()

        # Deliberately mismatch only the independent typed pin. The C child
        # has the correct fixture pin and reports what PostgreSQL returned.
        try:
            before = tcp_count()
            before_copy = copy_requests()
            marker = committed(3, "must not replay without typed identity")
            with policy(expected_system=other_system) as typed:
                with Supervisor(endpoint, relay, Receiver(standby, env), env, policy=typed).own() as denied:
                    start_standby()
                    if not denied.finished.wait(12) or denied.snapshot()[0][3] != "policy_refused":
                        raise RuntimeError("Native identity evidence bypassed the independent typed policy")
                    if (typed.verified or tcp_count() <= before or copy_requests() != before_copy or
                            not replication_empty() or sent_replayed(marker)):
                        raise RuntimeError("Unapproved typed identity admitted CopyBoth")
        finally:
            stop_standby()

        # The first refusal consumes a typed retry while the server is down.
        # Raise the durable floor via the separate login, then bring the
        # primary back before the second attempt so an accidental connect
        # would be observed.
        tcp_before = None

        def raise_between_attempts():
            nonlocal tcp_before
            raised = subprocess.run([consumer, "raise", system, timeline],
                                    env=authority.env(env, writer=True), capture_output=True, timeout=8)
            if raised.returncode or raised.stdout != b"raised\n":
                raise RuntimeError("Separate operator failed to raise the durable floor")
            authority.stop()
            authority.start()
            start_primary()
            tcp_before = tcp_count()

        call([pg / "pg_ctl", "-D", work / "db", "-m", "fast", "-w", "stop"], timeout=20)
        try:
            with policy(on_retry=raise_between_attempts) as typed:
                with Supervisor(endpoint, relay, Receiver(standby, env), env, policy=typed).own() as denied:
                    start_standby()
                    if not denied.finished.wait(18) or denied.outcome != "policy_stopped":
                        raise RuntimeError("The newer durable floor did not stop the retry")
                    attempts = denied.snapshot()
                    if (not typed.retry_seen.is_set() or typed.last_admission != b"generation_revoked"
                            or len(attempts) != 2 or attempts[1][1] is not None
                            or attempts[1][3] != "policy_refused" or tcp_count() != tcp_before):
                        raise RuntimeError("The revoked reconnect caused TCP egress")
        finally:
            if not (work / "db/postmaster.pid").exists():
                start_primary()
            stop_standby()

        def check_prelaunch_refusal(reason):
            before = tcp_count()
            try:
                with policy() as typed:
                    with Supervisor(endpoint, relay, Receiver(standby, env), env, policy=typed).own() as denied:
                        start_standby()
                        if not denied.finished.wait(12) or denied.outcome != "policy_stopped":
                            raise RuntimeError("Fresh policy did not stop before launch")
                        (_, receiver, _, outcome), = denied.snapshot()
                        if (typed.last_admission != reason or receiver is not None
                                or outcome != "policy_refused" or tcp_count() != before):
                            raise RuntimeError("Refused fresh policy caused TCP egress")
            finally:
                stop_standby()

        # Restore a new policy process against the still-running, restarted
        # authority. It must obtain the same revoked floor before launch.
        check_prelaunch_refusal(b"generation_revoked")

        # Keep the actual WAL endpoint alive while removing the floor socket.
        authority.stop()
        if (authority.socket / ".s.PGSQL.5432").exists():
            raise RuntimeError("Floor socket remained after shutdown")
        check_prelaunch_refusal(b"store_unavailable")

        # A fresh independently provisioned authority isolates the pre-CopyBoth
        # controls from the already revoked earlier receiver lifetime.
        pre_copy = work / "pre-copy-authority"
        pre_copy.mkdir(mode=0o700)
        with floor_authority(pre_copy, pg, call, system, other_system, timeline, ROLE) as copy_store:
            def raise_before_copy():
                raised = subprocess.run([consumer, "raise", system, timeline],
                                        env=copy_store.env(env, writer=True), capture_output=True, timeout=4)
                if raised.returncode or raised.stdout != b"raised\n":
                    raise RuntimeError("Separate operator failed to raise the pre-CopyBoth floor")

            def check_late_refusal(race, reason):
                before_tcp = tcp_count()
                before_identity = replication_commands(b"IDENTIFY_SYSTEM")
                before_copy = copy_requests()
                try:
                    with policy(before_identity=race, store=copy_store) as typed:
                        with Supervisor(endpoint, relay, Receiver(standby, env), env, policy=typed).own() as denied:
                            start_standby()
                            until(lambda: denied.finished.is_set() or copy_requests() != before_copy,
                                  "Pre-CopyBoth policy did not settle")
                            if copy_requests() != before_copy:
                                raise RuntimeError("START_REPLICATION crossed the revoked or unavailable pre-CopyBoth floor")
                            attempts = denied.snapshot()
                            if (typed.last_identity != reason or typed.verified
                                    or denied.outcome != "policy_stopped"
                                    or len(attempts) != 1 or attempts[0][1] is None
                                    or attempts[0][3] != "policy_refused"
                                    or tcp_count() <= before_tcp
                                    or replication_commands(b"IDENTIFY_SYSTEM") != before_identity + 1
                                    or not replication_empty()):
                                raise RuntimeError("Pre-CopyBoth refusal did not follow authenticated PostgreSQL identity")
                finally:
                    stop_standby()

            def stop_before_copy():
                copy_store.stop()
                if (copy_store.socket / ".s.PGSQL.5432").exists():
                    raise RuntimeError("Pre-CopyBoth floor socket remained after shutdown")

            check_late_refusal(stop_before_copy, b"store_unavailable")
            copy_store.start()
            check_late_refusal(raise_before_copy, b"generation_revoked")

        print("Installed typed policy gated live PG19 CopyBoth, a transport retry, durable floor revocation "
              "before TCP and after authenticated identity, and refused both missing-socket controls.", flush=True)

    def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        other = "2" if system == "1" else "1"
        with floor_authority(work, pg, call, system, other, timeline, ROLE) as authority:
            return exercise_with_authority(authority, other, work, env, pg, call, primary_sql,
                                           credentials, port, system, timeline, standby, local_relay,
                                           standby_sql, active_replication, sent_replayed, committed,
                                           replication_empty)

    return exercise
