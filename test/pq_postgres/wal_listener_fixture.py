"""Real PG19 qualification for the separately installed listening service."""
from contextlib import contextmanager
import json
import re
import select
import os
import shutil
import signal
import stat
import subprocess
from time import monotonic, sleep

from wal_floor_authority import floor_authority
from wal_listener_outcomes import abrupt_sender_loss, idle_deadline, recover_after_refusal
from wal_receiver_observer_fixture import DATABASE, LOGIN, startup_fields, write_config
from wal_stream_fixture import until


def scenario(owner, physical_bundle, digest, sql_bundle, sql_digest, floor_writer, *, measure_floor=False, rotation_pack=None):
    def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        other = "2" if system == "1" else "1"
        with floor_authority(work, pg, call, system, other, timeline, "fw_wal_receiver",
                             initial_floor=5) as authority:
            endpoint = local_relay / ".s.PGSQL.5432"
            config = work / "installed-listener.conf"
            fields = startup_fields(authority, work, local_relay, physical_bundle, digest,
                                    sql_bundle, sql_digest, system, timeline, retries=2)
            primary = work / "db"

            def standby_start():
                call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)

            def standby_stop():
                if (standby / "postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)

            def primary_start():
                if not (primary / "postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", primary, "-l", "server.log", "-w", "start"], timeout=20)

            def primary_stop():
                call([pg / "pg_ctl", "-D", primary, "-m", "fast", "-w", "stop"], timeout=20)

            def tcp_receipts():
                return (work / "server.log").read_bytes().count(b"connection received: host=127.0.0.1")

            def owner_ready(child):
                if child.poll() is not None:
                    _, error = child.communicate(timeout=2)
                    raise RuntimeError(f"Listener failed before binding: {error!r}")
                try:
                    info = endpoint.lstat()
                except FileNotFoundError:
                    return False
                return stat.S_ISSOCK(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600

            @contextmanager
            def running(changed=None, *, ready=True, mode=("--listen-observed",)):
                write_config(config, fields | (changed or {}))
                with config.open("rb") as source:
                    child = subprocess.Popen([owner, *mode], cwd=work, env=env,
                                             stdin=source, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                try:
                    if ready:
                        until(lambda: owner_ready(child), "Installed listener did not bind its private socket")
                    yield child
                finally:
                    if child.poll() is None:
                        child.terminate()
                        try:
                            child.communicate(timeout=7)
                        except subprocess.TimeoutExpired:
                            child.kill()
                            child.communicate(timeout=4)
                            raise
                    child.stderr.close()
                    standby_stop()

            def expect(child, code, label, *, timeout=15):
                _, error = child.communicate(timeout=timeout)
                if (child.returncode, error) != (code, f"wal_listener {label}\n".encode()):
                    raise RuntimeError(f"Unexpected listener decision: {child.returncode}, {error!r}")

            def current_receiver():
                pid = standby_sql("SELECT pid FROM pg_stat_wal_receiver WHERE status='streaming'")
                if pid is None or not pid.isdecimal() or not 2 <= int(pid) <= 2147483647:
                    raise RuntimeError("Owned standby did not identify its streaming child")
                return int(pid)

            def raise_floor(store, amount):
                result = subprocess.run([floor_writer, "raise-to", system, timeline, str(amount)],
                                        env=store.env(env, writer=True), capture_output=True, timeout=8)
                if (result.returncode, result.stdout, result.stderr) != (0, b"raised\n", b""):
                    raise RuntimeError("Dedicated typed operator did not durably raise the fixture floor")

            if rotation_pack is not None:
                from wal_rotation_fixture import exercise_rotation
                exercise_rotation(running, expect, standby_start, current_receiver,
                                  active_replication, committed, sent_replayed,
                                  primary_sql, standby_sql, replication_empty, tcp_receipts,
                                  work / "server.log", endpoint, standby / "postgresql.auto.conf",
                                  (owner.parent.parent /
                                   "lib/framework-db-pq-wal/framework-pq-physical-relay",
                                   physical_bundle, digest, system, timeline, env),
                                  work, port, rotation_pack)
                return

            if measure_floor:
                from wal_replay_benchmark import measure
                authority.sql("""
                    ALTER ROLE fw_floor_reader IN DATABASE fw_wal_policy
                    SET log_min_duration_statement = 0
                """)
                with running() as child:
                    standby_start()
                    sender = until(active_replication, "Lease measurement did not start streaming")
                    offset = authority.log.stat().st_size
                    start = monotonic()
                    samples = {"schema_version": 1,
                               "replay": measure(primary_sql, standby_sql, pace_seconds=1),
                               "measurement_elapsed_ms": round((monotonic() - start) * 1000)}
                    samples["floor_select_execution_us"] = [
                        round(float(value) * 1000) for value in re.findall(
                            rb"duration: ([0-9.]+) ms\s+execute [^:\n]+: .*fw_wal_floor_reader",
                            authority.log.read_bytes()[offset:])
                    ]
                    if active_replication() != sender:
                        raise RuntimeError("Lease measurement did not keep the same sender")
                    child.terminate()
                    expect(child, 0, "stopped")
                    until(replication_empty, "Lease measurement left its sender")
                    print("WAL listener floor benchmark " + json.dumps(samples, separators=(",", ":")), flush=True)
                return

            # Reproduce a valid but stale authority restore without disabling
            # monotone SQL guards. Keep the private socket directory inode.
            authority.stop()
            stale_authority = work / "earlier-floor-snapshot"
            shutil.copytree(authority.data, stale_authority)
            authority.start()
            raise_floor(authority, 6)

            with running({"retry_initial_ms": 5000, "retry_maximum_ms": 5000}) as child:
                standby_start()
                until(active_replication, "Generation 7 did not stream after observing floor 6")
                receiver = current_receiver()
                socket_inode = authority.socket.stat().st_ino
                before = tcp_receipts()
                os.kill(receiver, signal.SIGTERM)
                until(replication_empty, "Prior sender did not disconnect before restoring the floor")
                # Keep the healthy authority through another watch interval
                # while the owner reaps the exiting relay. Restore the stale
                # snapshot during the deliberately longer retry backoff.
                sleep(1.25)
                if child.poll() is not None:
                    raise RuntimeError("Previous listener did not enter its clean retry backoff")
                authority.stop()
                authority.data.rename(work / "newer-authority-state")
                shutil.copytree(stale_authority, authority.data)
                authority.start()
                if (authority.socket.stat().st_ino != socket_inode
                        or authority.sql("SELECT max(floor) FROM public.fw_wal_floor") != "5"):
                    raise RuntimeError("Fixture did not restore the earlier floor in place")
                until(lambda: child.poll() is not None or tcp_receipts() != before,
                      "Listener did not assess the floor on retry")
                if tcp_receipts() != before:
                    raise RuntimeError("Listener used a restored lower floor to reconnect upstream")
                expect(child, 1, "generation_refused")
                until(replication_empty, "Refused rollback left an upstream sender")
                if endpoint.exists():
                    raise RuntimeError("Refused rollback left the listener socket")

            # A new independent service starts after the operator explicitly
            # restores the authoritative higher floor on the owned database.
            raise_floor(authority, 6)

            def live_floor_change(store, change, expected):
                with running({"authority_directory": store.socket}) as child:
                    standby_start()
                    until(active_replication, "WAL did not stream before the live floor change")
                    before = tcp_receipts()
                    start = monotonic()
                    change()
                    try:
                        expect(child, 1, expected, timeout=5)
                    except subprocess.TimeoutExpired:
                        raise RuntimeError(f"Live WAL continued after {expected}") from None
                    until(replication_empty, "Live floor refusal left a sender")
                    if tcp_receipts() != before or endpoint.exists():
                        raise RuntimeError("Live floor refusal retried or left its listener socket")
                    print(f"Live WAL floor {expected}: {(monotonic() - start)*1000:.0f} ms "
                          "from starting the change to listener exit and zero senders.", flush=True)

            revoked = work / "live-revocation-authority"
            revoked.mkdir(mode=0o700)
            with floor_authority(revoked, pg, call, system, other, timeline, "fw_wal_receiver") as store:
                live_floor_change(store, lambda: raise_floor(store, 7), "generation_refused")

            def remove_authority_socket():
                authority.stop()
                if (authority.socket / ".s.PGSQL.5432").exists():
                    raise RuntimeError("Floor socket remained after owned authority shutdown")

            live_floor_change(authority, remove_authority_socket, "floor_unavailable")
            authority.start()

            lock = subprocess.Popen(
                [pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", authority.socket,
                 "-U", "fw_floor_admin", "-d", "fw_wal_policy"], cwd=work, env=env,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

            def block_floor_read():
                lock.stdin.write(b"BEGIN; LOCK TABLE public.fw_wal_floor IN ACCESS EXCLUSIVE MODE; SELECT 'held';\n")
                lock.stdin.flush()
                if not select.select([lock.stdout], [], [], 2)[0] or os.read(lock.stdout.fileno(), 5) != b"held\n":
                    raise RuntimeError("Owned authority did not acquire the floor-read lock")

            try:
                live_floor_change(authority, block_floor_read, "floor_unavailable")
            finally:
                try:
                    _, errors = lock.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    lock.kill()
                    lock.communicate(timeout=3)
                    raise
                if lock.returncode != 0 or errors:
                    raise RuntimeError("Owned floor locker did not close cleanly")

            # An existing inode, including a non-socket object, is never unlinked.
            endpoint.write_text("foreign sentinel")
            try:
                with running(ready=False) as child:
                    expect(child, 1, "socket_occupied")
                if endpoint.read_text() != "foreign sentinel":
                    raise RuntimeError("Listener modified the existing path")
            finally:
                endpoint.unlink()

            # Cleanup must preserve a replacement at the same path.
            moved = local_relay / "moved.sock"
            with running() as child:
                endpoint.rename(moved)
                endpoint.write_text("replacement sentinel")
                child.terminate()
                expect(child, 5, "listener_cleanup_failed")
                if endpoint.read_text() != "replacement sentinel" or not moved.is_socket():
                    raise RuntimeError("Listener removed or changed a replacement")
            endpoint.unlink()
            moved.unlink()

            # A failed initial connect with no retries consumes the lifetime.
            primary_stop()
            try:
                with running({"retry_count": 0}) as child:
                    standby_start()
                    expect(child, 4, "retry_exhausted")
                    if endpoint.exists():
                        raise RuntimeError("Exhausted listener left a pathname")
            finally:
                primary_start()

            missing = work / "unavailable-observer"
            missing.mkdir(mode=0o700)
            with running({"observer_directory": missing}) as child:
                before = tcp_receipts()
                standby_start()
                expect(child, 1, "observer_unavailable")
                if endpoint.exists() or tcp_receipts() != before or not replication_empty():
                    raise RuntimeError("Unavailable observer admitted an upstream session")

            recover_after_refusal(running=running, expect=expect, start_standby=standby_start,
                                  standby_log=work / "standby.log", stop_primary=primary_stop,
                                  start_primary=primary_start, active_replication=active_replication,
                                  committed=committed, sent_replayed=sent_replayed,
                                  replication_empty=replication_empty, endpoint=endpoint)
            abrupt_sender_loss(running=running, expect=expect, start_standby=standby_start,
                               active_replication=active_replication, primary_sql=primary_sql,
                               replication_empty=replication_empty, tcp_receipts=tcp_receipts,
                               endpoint=endpoint)
            idle_deadline(running=running, expect=expect, replication_empty=replication_empty,
                          tcp_receipts=tcp_receipts, endpoint=endpoint)
            print("Installed listener recovered a refused TCP connection, stopped after abrupt sender "
                  "loss, and removed its socket after the real 90-second idle deadline.", flush=True)

            with running() as child:
                standby_start()
                until(active_replication, "Listener did not stream before interrupt control")
                child.send_signal(signal.SIGINT)
                expect(child, 0, "stopped")
                until(replication_empty, "Interrupted listener left a sender")
                if endpoint.exists():
                    raise RuntimeError("Interrupted listener left its socket")

            with running() as child:
                standby_start()
                first_sender = until(active_replication, "Installed listener did not grant initial streaming")
                first_receiver = current_receiver()
                first = committed(2, "first listener replay")
                until(lambda: sent_replayed(first), "Initial listener stream did not replay")

                # Only the actual child of the owned standby is signalled.
                # PG19 libpq emits the clean Terminate frame on this exit.
                os.kill(first_receiver, signal.SIGTERM)
                second = committed(3, "listener replay after clean reconnect")
                def replacement_sender():
                    if child.poll() is not None:
                        _, error = child.communicate(timeout=2)
                        raise RuntimeError(f"Listener stopped before its replacement stream: {error!r}")
                    sender = active_replication()
                    return sender and sender != first_sender

                until(replacement_sender, "Same installed listener did not admit a fresh sender")
                if current_receiver() == first_receiver:
                    raise RuntimeError("Listener reused the prior kernel peer")
                until(lambda: sent_replayed(second), "Listener replacement did not replay")
                if standby_sql("SELECT id || ':' || value FROM public.fw_wal_marker ORDER BY id") != (
                        "1:physical baseline\n2:first listener replay\n3:listener replay after clean reconnect\n"
                        "4:listener recovered after TCP refusal"):
                    raise RuntimeError("Replayed listener markers disagreed")

                # Revoke the observer view grant through real WAL, then cause
                # its next accepted receiver to need a fresh observation.
                call([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", work / "local", "-p", str(port),
                      "-U", "fw_admin", "-d", DATABASE, "-c",
                      "REVOKE SELECT ON public.fw_wal_receiver_identity FROM " + LOGIN])
                fence = primary_sql("SELECT pg_current_wal_flush_lsn()")
                until(lambda: sent_replayed(fence), "Standby did not replay observer revocation")
                before = tcp_receipts()
                os.kill(current_receiver(), signal.SIGTERM)
                expect(child, 1, "observer_unavailable")
                until(replication_empty, "Revoked observer left a sender")
                if endpoint.exists() or tcp_receipts() != before:
                    raise RuntimeError("Revoked observer triggered TCP egress or stale listener")

            print("Installed listener replayed initial and fresh PG19 streams, preserved foreign socket paths, "
                  "and stopped on exhaustion and unavailable or revoked observers.", flush=True)
    return exercise
