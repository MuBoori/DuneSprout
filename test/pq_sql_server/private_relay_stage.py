"""Run the installed staging owner against a genuine PostgreSQL receiver."""
import socket
import subprocess

from wal_receiver_observer_fixture import write_config
from wal_stream_fixture import until


def qualify_stage(owner, authority, stage, work, env, pg, call, port,
                  system, timeline, standby, local_relay, standby_sql, replication_empty,
                  fields, cases, roots):
    schema = stage / "share/framework-db-pq/private-pair/schema.sql"
    authority.sql(schema.read_text())
    authority.sql("""
      CREATE ROLE fw_pair_provisioner LOGIN;
      GRANT CONNECT ON DATABASE fw_wal_policy TO fw_pair_provisioner;
      GRANT USAGE ON SCHEMA public TO fw_pair_provisioner;
      GRANT SELECT(binding_key, fingerprint, reader_login, reader_oid)
        ON public.fw_private_pair_binding TO fw_floor_reader;
      GRANT SELECT ON public.fw_private_pair_reader TO fw_floor_reader;
      GRANT INSERT(binding_key, fingerprint, reader_login)
        ON public.fw_private_pair_binding TO fw_pair_provisioner;
      GRANT SELECT(binding_key, fingerprint, reader_login, reader_oid, provisioner_login, provisioner_oid)
        ON public.fw_private_pair_binding TO fw_pair_provisioner;
      GRANT SELECT ON public.fw_private_pair_provisioner TO fw_pair_provisioner;
    """)
    relay = stage / "lib/framework-db-pq-wal/framework-pq-physical-relay"
    endpoint = local_relay / ".s.PGSQL.5432"
    config = work / "private-stage.conf"

    def args(operation, bundle):
        return [owner, operation, system, timeline, str(port), *roots, authority.socket, *bundle, relay]

    assert subprocess.run(args("establish", cases[0][1]), cwd=work, env=env, stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=10, check=True).stderr == b"established\n"
    physical_log = work / "server.log"
    def log_length():
        return physical_log.stat().st_size

    def one(candidate, outcome, overrides):
        before = log_length()
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(endpoint))
            listener.listen(1)
            listener.settimeout(15)
            bundle, digest = candidate
            write_config(config, fields | dict(physical_bundle=bundle, physical_sha384=digest) | overrides)
            try:
                call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)
                accepted, _ = listener.accept()
                with accepted, config.open("rb") as source:
                    until(lambda: standby_sql("SELECT status FROM pg_stat_wal_receiver") == "connecting",
                          "Standby did not expose a connecting receiver for private staging")
                    result = subprocess.run(args("stage", candidate), cwd=work, env=env, stdin=source,
                                            stdout=accepted, stderr=subprocess.PIPE, timeout=9)
                    assert (result.returncode, result.stderr) == (0, outcome.encode() + b"\n")
                assert replication_empty()
                observed = physical_log.read_bytes()[before:]
                assert b"received replication command:" not in observed
                assert b"connection received: host=127.0.0.1" not in observed
            finally:
                if (standby / "postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)
                endpoint.unlink(missing_ok=True)

    for name, candidate, outcome in cases:
        try:
            one(candidate, outcome, {})
        except (AssertionError, RuntimeError) as exc:
            raise AssertionError(f"Private staging control failure ({name})") from exc
    for field, alternate in (
        ("endpoint_key", "other"), ("authority_database", "other_policy"),
        ("authority_login", "other_reader"), ("physical_sequence", 8),
        ("system_identifier", "2" if system == "1" else "1"),
        ("timeline", 2 if int(timeline) == 1 else 1), ("physical_role", "other_receiver"),
    ):
        try:
            one(cases[0][1], "configuration", {field: alternate})
        except (AssertionError, RuntimeError) as exc:
            raise AssertionError(f"Private staging accepted or misclassified conflicting {field}") from exc
    authority.sql("UPDATE public.fw_wal_floor SET floor=7 WHERE endpoint_key='tested_primary'")
    one(cases[0][1], "generation_refused", {})
    authority.stop()
    try:
        one(cases[0][1], "floor_unavailable", {})
    finally:
        authority.start()
    print("Installed private relay staged the sealed bundle and refused seven conflicting startup fields, "
          "a revoked generation and an unavailable authority before upstream TCP.")
