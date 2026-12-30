"""Real PG19 qualification of the installed inherited-socket process owner."""
from contextlib import contextmanager
import signal
import shutil
import socket
import subprocess

from wal_floor_authority import floor_authority
from wal_stream_fixture import ROLE, until
from wal_supervisor import Receiver


def scenario(owner, physical_bundle, digest, sql_bundle, sql_digest):
    def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        other = "2" if system == "1" else "1"
        with floor_authority(work, pg, call, system, other, timeline, ROLE) as authority:
            endpoint = local_relay / ".s.PGSQL.5432"
            cfg = work / "installed-owner.conf"
            fields = dict(
                version=1, sql_role="fw_sql", physical_role=ROLE,
                sql_sequence=6, sql_bundle=sql_bundle, sql_sha384=sql_digest,
                physical_sequence=7, physical_bundle=physical_bundle, physical_sha384=digest,
                authority_directory=authority.socket, authority_login="fw_floor_reader",
                authority_database="fw_wal_policy", receiver_directory=local_relay,
                system_identifier=system, timeline=timeline, endpoint_key="tested_primary",
                retry_count=0, retry_initial_ms=200, retry_maximum_ms=200)
            cfg.write_text("".join(f"{name}={value}\n" for name, value in fields.items()))
            cfg.chmod(0o600)
            authority.sql(f"DELETE FROM public.fw_wal_floor WHERE cluster_id='{other}'")
            primary_sql("ALTER SYSTEM SET log_replication_commands='on'")
            primary_sql("SELECT pg_reload_conf()")
            until(lambda: primary_sql("SELECT current_setting('log_replication_commands')='on'") == "t",
                  "Primary did not record replication commands")

            def count(event):
                return (work / "server.log").read_bytes().count(event)

            def stop_standby():
                if (standby / "postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)

            @contextmanager
            def inherited_owner(*, wrong_peer=False, binary=owner):
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                    listener.bind(str(endpoint))
                    listener.listen(1)
                    listener.settimeout(12)
                    try:
                        call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)
                        connection, _ = listener.accept()
                        with connection, cfg.open("rb") as config:
                            receiver = until(Receiver(standby, env), "No owned WAL receiver child")
                            expected = receiver + 1 if wrong_peer else receiver
                            child = subprocess.Popen([binary, "--serve-one", str(expected)],
                                                     stdin=config, stdout=connection,
                                                     stderr=subprocess.PIPE, env=env)
                        try:
                            yield child
                        finally:
                            if child.poll() is None:
                                child.terminate()
                                try:
                                    child.communicate(timeout=4)
                                except subprocess.TimeoutExpired:
                                    child.kill()
                                    child.communicate(timeout=4)
                                    raise
                            child.stderr.close()
                    finally:
                        stop_standby()
                        endpoint.unlink(missing_ok=True)

            def expect(child, code, label):
                _, error = child.communicate(timeout=9)
                if child.returncode != code or error != f"wal_session {label}\n".encode():
                    raise RuntimeError(f"Unexpected installed owner decision: {child.returncode}, {error!r}")

            tcp = b"connection received: host=127.0.0.1"
            identity = b"received replication command: IDENTIFY_SYSTEM"
            start = b"received replication command: START_REPLICATION"

            unrelated, peer = socket.socketpair()
            with unrelated, peer, cfg.open("rb") as config:
                result = subprocess.run([owner, "--serve-one", "2"], stdin=config, stdout=unrelated,
                                        stderr=subprocess.PIPE, env=env, timeout=5)
                if (result.returncode, result.stderr) != (1, b"wal_session socket_refused\n"):
                    raise RuntimeError("An unbound Unix socket entered the installed owner")

            relocated = work / "wrong-stage"
            unexpected_owner = relocated / "bin/framework-pq-wal-receiver"
            unexpected_owner.parent.mkdir(parents=True)
            shutil.copy2(owner, unexpected_owner)
            invalid_relay = relocated / "lib/framework-db-pq-wal/framework-pq-physical-relay"
            invalid_relay.parent.mkdir(parents=True)
            invalid_relay.write_bytes(b"unapproved installed relay")
            invalid_relay.chmod(0o700)
            before = count(tcp)
            with inherited_owner(binary=unexpected_owner) as child:
                expect(child, 1, "relay_unavailable")
                if count(tcp) != before:
                    raise RuntimeError("An unapproved installed binary reached TCP")

            # The owner accepts the socket path but the private relay checks
            # kernel peer credentials before opening the remote endpoint.
            before = count(tcp)
            with inherited_owner(wrong_peer=True) as child:
                expect(child, 1, "relay_refused")
                if count(tcp) != before:
                    raise RuntimeError("Unapproved inherited socket peer reached TCP")

            # Fixture-only read view. It returns the actual binding twice
            # (approval and prelaunch recheck), then withholds it from the
            # independent post-identity check. Nothing in the installed
            # executable accepts a test hook or test command.
            authority.sql("""
                ALTER VIEW public.fw_wal_floor_reader RENAME TO fw_wal_floor_fixture_original;
                CREATE SEQUENCE public.fw_floor_reads;
                GRANT USAGE ON public.fw_floor_reads TO fw_floor_reader;
                CREATE VIEW public.fw_wal_floor_reader WITH (security_invoker=true, security_barrier=true) AS
                  SELECT * FROM public.fw_wal_floor_fixture_original
                  WHERE nextval('public.fw_floor_reads') < 3;
                GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_reader;
            """)
            before_tcp, before_identity, before_start = count(tcp), count(identity), count(start)
            try:
                with inherited_owner() as child:
                    expect(child, 1, "floor_binding_missing")
                    if (count(tcp) != before_tcp + 1 or count(identity) != before_identity + 1
                            or count(start) != before_start or not replication_empty()):
                        raise RuntimeError("A refused post-identity check escaped the installed grant")
                if authority.sql("SELECT last_value FROM public.fw_floor_reads") != "3":
                    raise RuntimeError("Installed owner did not perform the third floor check")
            finally:
                authority.sql("""
                    DROP VIEW public.fw_wal_floor_reader;
                    DROP SEQUENCE public.fw_floor_reads;
                    ALTER VIEW public.fw_wal_floor_fixture_original RENAME TO fw_wal_floor_reader;
                """)

            before_start = count(start)
            with inherited_owner() as child:
                until(active_replication, "Installed owner did not start physical streaming")
                fence = committed(2, "installed inherited WAL owner")
                until(lambda: sent_replayed(fence), "Installed owner did not carry committed WAL")
                if (standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=2")
                        != "installed inherited WAL owner" or count(start) != before_start + 1):
                    raise RuntimeError("Installed owner replay or CopyBoth accounting disagreed")
                child.terminate()
                expect(child, 0, "stopped")
                until(replication_empty, "Installed owner did not reap its active sender")

            with inherited_owner() as child:
                until(active_replication, "Installed owner did not start before interrupt")
                child.send_signal(signal.SIGINT)
                expect(child, 0, "stopped")
                until(replication_empty, "Interrupt did not close the active PostgreSQL sender")

            call([pg / "pg_ctl", "-D", work / "db", "-m", "fast", "-w", "stop"], timeout=20)
            try:
                with inherited_owner() as child:
                    expect(child, 4, "transport_refused")
            finally:
                call([pg / "pg_ctl", "-D", work / "db", "-l", "server.log", "-w", "start"], timeout=20)

            authority.sql("UPDATE public.fw_wal_floor SET floor=7")
            before = count(tcp)
            with inherited_owner() as child:
                expect(child, 1, "generation_refused")
                if count(tcp) != before:
                    raise RuntimeError("Revoked installed owner reached TCP")
            print("Installed inherited-socket owner authenticated, replayed WAL, denied both gates, and reaped on stop.",
                  flush=True)

    return exercise
