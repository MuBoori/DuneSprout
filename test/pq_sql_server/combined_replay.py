"""Verify CopyBoth and replay using the installed owner and the combined guard."""
import stat
import subprocess

from wal_floor_authority import floor_authority
from wal_receiver_observer_fixture import provision, startup_fields, write_config
from wal_stream_fixture import ROLE, streaming, until


def qualify_replay(work, stage, pg, local, env, run, sql, port, identity, physical,
                   physical_bundle, sql_bundle, hold_sql, *, private_stage=None):
    def call(command, **options):
        return run(command, **options).stdout.strip()

    def primary_sql(statement):
        return call([*sql, "-c", statement])

    assert primary_sql("SHOW fsync") == "on"
    assert primary_sql("SHOW synchronous_commit") == "on"
    primary_sql("ALTER SYSTEM SET log_replication_commands='on'")
    if private_stage is not None:
        primary_sql("ALTER SYSTEM SET log_connections='receipt'")
    primary_sql("SELECT pg_reload_conf()")
    until(lambda: primary_sql("SHOW log_replication_commands") == "on",
          "Owned primary did not record physical stream commands")

    owner = stage / "bin/framework-pq-wal-receiver"
    schema = stage / "share/framework-db-pq-wal/observer/standby-identity.sql"
    provision(primary_sql, pg, call, local, port, env, schema)
    credentials = work / "replay-fixture"
    credentials.mkdir(mode=0o700)

    def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        other = "2" if system == "1" else "1"
        with floor_authority(work, pg, call, system, other, timeline, ROLE, initial_floor=6) as authority:
            config = work / "combined-owner.conf"
            fields = startup_fields(authority, work, local_relay, *physical_bundle, *sql_bundle,
                                    system, timeline, retries=0)
            write_config(config, fields | dict(sql_role="fw_guard_reader", sql_sequence=1))
            # The cold copy inherits primary server settings. This standby
            # accepts only private Unix peers and has no inbound PQ service.
            with (standby / "postgresql.auto.conf").open("a") as settings:
                settings.write("shared_preload_libraries=''\nport=5432\n")
            endpoint = local_relay / ".s.PGSQL.5432"
            log = work / "server.log"
            start_command = b"received replication command: START_REPLICATION"
            before = log.read_bytes().count(start_command)
            with config.open("rb") as source, subprocess.Popen(
                [owner, "--listen-observed"], stdin=source, stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE, cwd=work, env=env,
            ) as listener:
                try:
                    def ready():
                        if listener.poll() is not None:
                            raise RuntimeError(f"Installed listener refused startup: {listener.stderr.read(256)!r}")
                        try:
                            info = endpoint.lstat()
                        except FileNotFoundError:
                            return False
                        return stat.S_ISSOCK(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600

                    until(ready, "Installed listener did not bind its private socket")
                    with hold_sql():
                        call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)
                        sender = until(active_replication, "Installed owner did not enter physical streaming")
                        assert standby_sql("SELECT count(*) FROM public.fw_wal_marker WHERE id=2") == "0"
                        fence = committed(2, "combined guard replay")
                        until(lambda: sent_replayed(fence), "Committed marker fence did not replay")
                        assert standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=2") == "combined guard replay"
                        assert active_replication() == sender
                        assert log.read_bytes().count(start_command) == before + 1
                    listener.terminate()
                    _, error = listener.communicate(timeout=8)
                    assert (listener.returncode, error) == (0, b"wal_listener stopped\n")
                    until(replication_empty, "Installed owner did not retire its physical sender")
                    assert not endpoint.exists()
                finally:
                    if listener.poll() is None:
                        listener.kill()
                        listener.communicate(timeout=5)
                    if (standby / "postmaster.pid").exists():
                        call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)
            if private_stage is not None:
                from private_relay_stage import qualify_stage

                stage_probe, cases, roots = private_stage
                qualify_stage(stage_probe, authority, stage, work, env, pg, call, port,
                              system, timeline, standby, local_relay, standby_sql, replication_empty,
                              fields | dict(sql_role="fw_guard_reader", sql_sequence=1), cases, roots)

    streaming(work, env, pg, call, primary_sql, credentials, port, *identity, physical,
              scenario=exercise, observer=True)
    print("The installed owner carried one certified CopyBoth session through committed marker replay while SQL stayed available.")
