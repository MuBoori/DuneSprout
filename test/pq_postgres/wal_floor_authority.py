"""Independent private PostgreSQL for the adopted physical policy fixture."""
from contextlib import contextmanager
from pathlib import Path
import re
from urllib.parse import urlencode


class Authority:
    def __init__(self, work, pg, call):
        self.pg = pg
        self.call = call
        self.data = work / "floor-db"
        self.log = work / "floor-db.log"
        self.socket = work / "floor-socket"
        self.socket.mkdir(mode=0o700)

    def env(self, env, *, writer=False):
        login = "fw_floor_writer" if writer else "fw_floor_reader"
        uri = "postgresql:///?" + urlencode(dict(host=self.socket, dbname="fw_wal_policy", user=login))
        return dict(env, FW_WAL_FLOOR_URI=uri)

    def start(self):
        self.call([self.pg / "pg_ctl", "-D", self.data, "-l", self.log, "-w", "start",
                   "-o", f"-c fsync=on -k {self.socket} -h '' -p 5432 -c unix_socket_permissions=0700"], timeout=20)

    def stop(self):
        if (self.data / "postmaster.pid").exists():
            self.call([self.pg / "pg_ctl", "-D", self.data, "-m", "fast", "-w", "stop"], timeout=20)

    def sql(self, statement, *, database="fw_wal_policy"):
        return self.call([self.pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1",
                          "-h", self.socket, "-p", "5432", "-U", "fw_floor_admin", "-d", database, "-c", statement])

    def provision(self, system, other_system, timeline, physical_role, initial_floor):
        if (any(not re.fullmatch(r"[1-9][0-9]{0,19}", pin) for pin in (system, other_system))
                or not re.fullmatch(r"[1-9][0-9]{0,9}", timeline)
                or physical_role != "fw_wal_receiver" or initial_floor not in (5, 6)):
            raise RuntimeError("Unexpected owned physical floor binding")
        self.sql("CREATE DATABASE fw_wal_policy", database="postgres")
        self.sql("""REVOKE ALL ON DATABASE fw_wal_policy FROM PUBLIC;
            REVOKE ALL ON SCHEMA public FROM PUBLIC;
            CREATE ROLE fw_floor_reader LOGIN; CREATE ROLE fw_floor_writer LOGIN;
            GRANT CONNECT ON DATABASE fw_wal_policy TO fw_floor_reader, fw_floor_writer;
            GRANT USAGE ON SCHEMA public TO fw_floor_reader, fw_floor_writer""")
        schema = Path(__file__).resolve().parents[1] / "wal_floor" / "schema.sql"
        self.sql(schema.read_text())
        views = (schema.with_name("reader-view.sql").read_text()
                 + schema.with_name("writer-view.sql").read_text())
        self.sql("BEGIN; SET LOCAL search_path = pg_catalog, pg_temp;\n" + views + f"""INSERT INTO public.fw_wal_floor
            SELECT pin, {timeline}, '{physical_role}', 'tested_primary', {initial_floor},
                   'fw_floor_reader', 'fw_floor_reader'::regrole::oid,
                   'fw_floor_writer', 'fw_floor_writer'::regrole::oid
            FROM (VALUES ('{system}'), ('{other_system}')) AS bindings(pin);
            GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor)
              ON public.fw_wal_floor TO fw_floor_reader, fw_floor_writer;
            GRANT SELECT(reader,reader_oid) ON public.fw_wal_floor TO fw_floor_reader;
            GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_reader;
            GRANT UPDATE(floor) ON public.fw_wal_floor TO fw_floor_writer;
            GRANT SELECT(writer,writer_oid) ON public.fw_wal_floor TO fw_floor_writer;
            GRANT SELECT ON public.fw_wal_floor_writer TO fw_floor_writer; COMMIT""")
        if self.sql("SELECT current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'") != "t":
            raise RuntimeError("Floor authority requires durable COMMIT")


@contextmanager
def floor_authority(work, pg, call, system, other_system, timeline, physical_role, *, initial_floor=6):
    store = Authority(work, pg, call)
    call([pg / "initdb", "-D", store.data, "--username=fw_floor_admin",
          "--auth-local=trust", "--auth-host=reject", "--no-locale", "--encoding=UTF8"], timeout=25)
    try:
        store.start()
        store.provision(system, other_system, timeline, physical_role, initial_floor)
        yield store
    finally:
        store.stop()
