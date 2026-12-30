"""Physical PostgreSQL 19 standby with separate authenticated application endpoints."""
import argparse
from contextlib import ExitStack
from functools import partial
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
from time import monotonic, sleep
from pki_fixture import issue as issue_certificate
from qualify import run


def main():
    ap = argparse.ArgumentParser()
    for name in ("pg-bindir","openssl-prefix","server-openssl-prefix"):
        ap.add_argument("--"+name,type=Path,required=True)
    consumer = ap.add_mutually_exclusive_group(required=True)
    consumer.add_argument("--eio-probe", type=Path)
    consumer.add_argument("--operator-probe", type=Path)
    ap.add_argument("--operator-helper", type=Path)
    ap.add_argument("--operator-packer", type=Path)
    ap.add_argument("--deploy-probe", type=Path)
    ap.add_argument("--deploy-fixture", type=Path)
    args = ap.parse_args()
    installed = args.operator_probe is not None
    if installed != (args.operator_helper is not None) or installed != (args.operator_packer is not None):
        ap.error("Installed consumer requires its helper and packer")
    if args.deploy_fixture and not args.deploy_probe:
        ap.error("A deployment fixture requires its probe")
    if args.deploy_probe and not installed:
        ap.error("Deployment probe requires the installed operator fixture")
    probe = (args.operator_probe if installed else args.eio_probe).resolve()
    deploy = args.deploy_probe.resolve() if args.deploy_probe else None
    pg, client_ssl, server_ssl = [v.resolve() for v in
        (args.pg_bindir,args.openssl_prefix,args.server_openssl_prefix)]
    src = Path(__file__).resolve().parent
    if deploy:
        sys.path.insert(0, str(src.parent))
        from discovery_schema import DiscoverySchema
        result_schema = DiscoverySchema(json.loads(
            (src.parents[1] / "docs/pq-postgres-deployment-result-v1.schema.json").read_text()))
    native = src.parents[1] / "lib/db_pq/native"
    with tempfile.TemporaryDirectory(prefix="fw-pq-route-",dir="/tmp") as tmp, ExitStack() as cleanup:
        root = Path(tmp).resolve() if installed else Path(tmp)
        env = {"PATH":os.defpath,"LC_ALL":"C","HOME":tmp,"OPENSSL_CONF":"/dev/null"}
        call = lambda argv,**kw: run(argv,env=env,cwd=root,**kw)
        ssl = lambda *argv: call([client_ssl/"bin/openssl",*argv])
        if (call([pg/"postgres","--version"]) != "postgres (PostgreSQL) 19.0"
                or not ssl("version").startswith("OpenSSL 3.5.10+ds.1 ")):
            raise RuntimeError("Unexpected qualification versions")
        issue = partial(issue_certificate,root,ssl)
        def server_ca(label): return label+"-servers" if installed else "servers"
        if not installed:
            issue("servers","servers")
        (root/"ack-listener").mkdir(mode=0o700)
        labels = ["primary","standby"]
        ports = {}
        with ExitStack() as reserved:
            for label in labels:
                s = reserved.enter_context(socket.socket())
                s.bind(("127.0.0.1",0))
                ports[label] = s.getsockname()[1]

        def port_binding(label,port):
            path = root/(label+"-credentials")/"endpoint.port"
            path.write_bytes(struct.pack("!H",port))
            path.chmod(0o600)

        linux = sys.platform.startswith("linux")
        ext = ".so" if linux else ".dylib"
        shared = ["-shared"] if linux else ["-bundle","-undefined","dynamic_lookup"]
        for label in labels:
            define = "-DFWPQ_"+label.upper()+"_FIXTURE"
            if not installed:
                call(["cc","-std=c11","-Wall","-Wextra","-Werror",define,"-I"+str(client_ssl/"include"),
                  *[native/name for name in ("profile.c","mutual.c","driver_helper.c")],
                  client_ssl/"lib/libssl.a",client_ssl/"lib/libcrypto.a",
                  *(["-ldl","-pthread"] if linux else []),"-o",label+"-helper"],timeout=75)
            call(["cc","-I"+str(native),"-fPIC",*shared,define,"-I"+call([pg/"pg_config","--includedir-server"]),
                  "-I"+str(server_ssl/"include"),src/"server_guard.c","-L"+str(server_ssl/"lib"),
                  "-lssl","-lcrypto","-o",label+ext],timeout=60)
            for suffix in ("local","listener","credentials","operator"):
                (root/(label+"-"+suffix)).mkdir(mode=0o700)
            if installed:
                issue(server_ca(label),server_ca(label))
            issue(label+"-server",label+"-server",server_ca(label),"serverAuth",dns=label+".db.test")
            issue(label+"-ca",label+"-ca")
            issue(label+"-client","framework-"+label+"-reader",label+"-ca","clientAuth")
            dest = root/(label+"-credentials")
            for source,name in ((server_ca(label)+".der","server-authority.der"),(label+"-client.der","identity.der"),
                                (label+"-ca.der","authority.der")):
                shutil.copyfile(root/source,dest/name); (dest/name).chmod(0o600)
            ssl("pkcs8","-topk8","-nocrypt","-in",label+"-client.key","-outform","DER","-out",str(dest/"identity.pk8"))
            (dest/"identity.pk8").chmod(0o600)
            port_binding(label,ports[label])
            if installed:
                issue(label+"-rotated","framework-"+label+"-reader",label+"-ca","clientAuth")
                key = root/(label+"-rotated.pk8")
                ssl("pkcs8","-topk8","-nocrypt","-in",label+"-rotated.key","-outform","DER","-out",key)
                key.chmod(0o600)
                (root/(label+"-rotated.der")).chmod(0o600)

        def data(label): return root/(label+"-data")
        def configure(label):
            role = "fw_"+label+"_reader"
            cfg = ["listen_addresses='127.0.0.1'",f"port={ports[label]}",
                   f"unix_socket_directories='{root}/{label}-local'","unix_socket_permissions=0700",
                   f"shared_preload_libraries='{root}/{label}{ext}'","ssl=on","ssl_sni=off",
                   f"ssl_cert_file='{root}/{label}-server.pem'",f"ssl_key_file='{root}/{label}-server.key'",
                   f"ssl_ca_file='{root}/{label}-ca.pem'","ssl_min_protocol_version='TLSv1.3'",
                   "ssl_max_protocol_version='TLSv1.3'","ssl_groups='MLKEM768'","ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'",
                   "fsync=on","hot_standby=on","log_line_prefix='%u %p '"]
            if installed:
                cfg.append("log_connections='receipt'")
            if label == "standby":
                cfg += [f"primary_conninfo='host={root}/primary-local port={ports['primary']} user=fw_wal sslmode=disable gssencmode=disable'"]
            (data(label)/"postgresql.auto.conf").write_text("\n".join(cfg)+"\n")
            hba = "local all fw_admin trust\n"
            if label == "primary": hba += "local replication fw_wal trust\n"
            hba += (f"hostssl postgres {role} 127.0.0.1/32 cert clientname=DN map=fw_pq\n"
                    "host all all 127.0.0.1/32 reject\nhost replication all 127.0.0.1/32 reject\n")
            (data(label)/"pg_hba.conf").write_text(hba)
            (data(label)/"pg_ident.conf").write_text("fw_pq CN=framework-"+label+"-reader "+role+"\n")
            ca = data(label)/"fw-pq-client-anchor.der"
            shutil.copyfile(root/(label+"-ca.der"),ca); ca.chmod(0o600)
        def start(label):
            call([pg/"pg_ctl","-D",data(label),"-l",label+".log","-t","60","-w","start"],timeout=70)
        def stop(label):
            if (data(label)/"postmaster.pid").exists():
                call([pg/"pg_ctl","-D",data(label),"-t","15","-w","-m","fast","stop"],timeout=20)
        def sql(label,q):
            return call([pg/"psql","-XqAtw","-v","ON_ERROR_STOP=1","-h",root/(label+"-local"),
                         "-p",str(ports[label]),"-U","fw_admin","-d","postgres","-c",q],timeout=10)
        def wait(label,q):
            deadline = monotonic()+10
            while sql(label,q)!="t":
                if monotonic()>deadline: raise RuntimeError("Replication observation timed out")
                sleep(.04)
        def lsn():
            value = sql("primary","SELECT pg_current_wal_flush_lsn()")
            if not re.fullmatch(r"[0-9A-F]+/[0-9A-F]+",value): raise RuntimeError("Unexpected LSN")
            return value
        def catch_up():
            wait("standby",f"SELECT pg_last_wal_replay_lsn() >= '{lsn()}'::pg_lsn")
        def bundle(label, port, sequence):
            files = root/(label+"-credentials")
            identity = files/"identity.der" if sequence == 1 else root/(label+"-rotated.der")
            key = files/"identity.pk8" if sequence == 1 else root/(label+"-rotated.pk8")
            target = Path(tempfile.mkdtemp(prefix="approved-",dir=root))/"reader.bundle"
            digest = call([args.operator_packer.resolve(),"--sequence",str(sequence),"--address","127.0.0.1",
                "--port",str(port),"--dns",label+".db.test","--role","fw_"+label+"_reader","--database","postgres",
                "--client-cn","framework-"+label+"-reader","--server-ca",files/"server-authority.der",
                "--client-ca",files/"authority.der","--client-cert",identity,"--client-key",key,"--output",target])
            return [target,digest]
        def argv(mode,p=None,s=None):
            if not installed:
                return [probe,"router",root,str(p or ports["primary"]),str(s or ports["standby"]),mode]
            command = [probe,args.operator_helper.resolve(),root,mode]
            if mode != "collapsed":
                command += bundle("primary",p or ports["primary"],1)
                command += bundle("standby",s or ports["standby"],1)
            if mode == "rotate":
                command += bundle("primary",ports["standby"],2)
                command += bundle("primary",ports["primary"],2)
                command += bundle("standby",ports["standby"],2)
            return command
        def route(mode,p=None,s=None):
            try:
                result = call(argv(mode,p,s),timeout=15)
            except RuntimeError as exc:
                raise RuntimeError(f"Routing control failed: {mode}") from exc
            if result != ("collapsed_refused" if mode=="collapsed" else "routed"):
                raise RuntimeError(f"Unexpected routing result: {mode}")
        def deploy_config(phase, fence):
            rows = dict(helper=args.operator_helper.resolve(), database="postgres", phase=phase, fence=fence)
            for label in labels:
                material, digest = bundle(label, ports[label], 1)
                rows.update({f"{label}_{key}": value for key, value in (
                    ("role", f"fw_{label}_reader"), ("directory", root/(label+"-operator")),
                    ("sequence", 1), ("floor", 0), ("bundle", material), ("sha384", digest),
                )})
            return "".join(f"{key}={value}\n" for key, value in rows.items())

        def deployment(data, *, phase=None, refused=None, authorized=True):
            command = [deploy, "--authorized-read-only"] if authorized else [deploy]
            result = subprocess.run(command, env=env, cwd=root, input=data, capture_output=True,
                                    encoding="ascii", timeout=15)
            if refused:
                expected = {"ok": False, "stage": refused}
                if result.returncode != 2 or result.stdout or json.loads(result.stderr) != expected:
                    raise RuntimeError("Deployment probe did not return its fixed refusal")
            else:
                expected = {"ok": True, "phase": phase}
                if result.returncode or result.stderr or json.loads(result.stdout) != expected:
                    stage = re.fullmatch(r'\{"ok":false,"stage":"([a-z_]+)"\}\n', result.stderr)
                    label = stage[1] if stage else "unexpected_output"
                    raise RuntimeError(f"Deployment probe did not confirm {phase}: {label}")
            output = result.stderr if refused else result.stdout
            if output.count("\n") != 1 or not result_schema.accepts(json.loads(output)):
                raise RuntimeError("Deployment result violated its published v1 schema")

        def offset(label): return (root/(label+".log")).stat().st_size
        def observed(label,pos,token):
            with (root/(label+".log")).open("rb") as stream:
                stream.seek(pos)
                tail = stream.read(65537)
                if len(tail) > 65536: raise RuntimeError("Routing observer log exceeded its bound")
                return token.encode() in tail

        def restart_with_floor():
            old = bundle("primary", ports["primary"], 1)
            replacement = bundle("primary", ports["primary"], 2)
            launch = [probe, args.operator_helper.resolve(), root]
            floor_path = root / "primary-revoked-through"
            with subprocess.Popen([*launch, "restart_revoke", "0", *old], cwd=root, env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as current:
                try:
                    if not select.select([current.stdout], [], [], 10)[0]:
                        raise RuntimeError("Initial operator did not report its certificate")
                    original_serial = current.stdout.readline().strip()
                    if not re.fullmatch(r"[0-9]+", original_serial):
                        raise RuntimeError("Invalid initial certificate serial")
                    fd = os.open(floor_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                    with os.fdopen(fd, "w", encoding="ascii") as persisted:
                        persisted.write("1\n")
                        persisted.flush()
                        os.fsync(persisted.fileno())
                    stdout, _ = current.communicate("revoke\n", timeout=12)
                    if current.returncode or stdout.strip() != "revoked":
                        raise RuntimeError("Original operator did not retire its revoked helper")
                finally:
                    if current.poll() is None:
                        current.kill()
                        current.wait(timeout=3)
            wait("primary", "SELECT count(*) = 0 FROM pg_stat_activity WHERE usename='fw_primary_reader'")
            floor = floor_path.read_text(encoding="ascii").strip()
            begin = offset("primary")
            if call([*launch, "restart_refuse", floor, *old], timeout=12) != "superseded":
                raise RuntimeError("Restart accepted a bundle at the persisted floor")
            if any(observed("primary", begin, token) for token in
                   ("FWPQ client certificate path checked", "FWPQ certificate role authorized",
                    "connection received", "fw_route_tls_identity")):
                raise RuntimeError("Revoked bundle reached the server after restart")
            next_serial = call([*launch, "restart_recover", floor, *old, *replacement], timeout=12)
            if not re.fullmatch(r"[0-9]+", next_serial) or next_serial == original_serial:
                raise RuntimeError("Restart did not recover with the replacement certificate")
            if not observed("primary", begin, "FWPQ certificate role authorized"):
                raise RuntimeError("Replacement was not authenticated by PostgreSQL")
            wait("primary", "SELECT count(*) = 0 FROM pg_stat_activity WHERE usename='fw_primary_reader'")
            print("Installed restart loaded its persisted floor, refused the revoked bundle without a handshake, "
                  "and recovered with the replacement certificate.", flush=True)

        call([pg/"initdb","-D",data("primary"),"--username=fw_admin","--auth-local=trust","--auth-host=reject",
              "--no-sync","--no-locale","--encoding=UTF8"],timeout=60)
        configure("primary")
        cleanup.callback(stop,"primary")
        start("primary")
        sql("primary","""
          CREATE ROLE fw_wal LOGIN REPLICATION; CREATE ROLE fw_primary_reader LOGIN; CREATE ROLE fw_standby_reader LOGIN;
          REVOKE ALL ON DATABASE postgres FROM PUBLIC;
          GRANT CONNECT ON DATABASE postgres TO fw_primary_reader,fw_standby_reader;
          ALTER ROLE fw_primary_reader SET log_statement='all'; ALTER ROLE fw_standby_reader SET log_statement='all';
          CREATE TABLE public.fw_route_marker(id int PRIMARY KEY); INSERT INTO public.fw_route_marker VALUES(1);
          CREATE TABLE public.fw_route_guard(id int PRIMARY KEY); INSERT INTO public.fw_route_guard VALUES(1);
          CREATE VIEW public.fw_route_identity AS SELECT session_user::text AS session_login,current_user::text AS effective_login,
            current_setting('transaction_read_only')='on' AS read_only,pg_is_in_recovery() AS recovery;
          CREATE VIEW public.fw_route_tls_identity AS
            SELECT client_serial::text AS serial FROM pg_stat_ssl WHERE pid = pg_backend_pid() AND ssl;
          GRANT SELECT ON public.fw_route_tls_identity TO fw_primary_reader,fw_standby_reader;
          GRANT USAGE ON SCHEMA public TO fw_primary_reader,fw_standby_reader;
          GRANT SELECT ON public.fw_route_marker,public.fw_route_guard,public.fw_route_identity TO fw_primary_reader,fw_standby_reader
        """)
        if deploy:
            fixture = args.deploy_fixture or src.parents[1] / "bin/pq_deployment_probe/deploy_fixture.sql"
            sql("primary", fixture.read_text(encoding="ascii"))
            sql("primary", """GRANT SELECT ON public.fw_deploy_marker, public.fw_deploy_route_status
                TO fw_primary_reader, fw_standby_reader""")
        if installed:
            sql("primary", call([probe, "tenant_schema"]))
            sql("primary", """
              INSERT INTO public.fw_tenants (id) OVERRIDING SYSTEM VALUE VALUES (1), (2);
              INSERT INTO public.fw_tenant_bindings (login_name,login_oid,tenant_id,active,lock_slot)
                SELECT rolname,oid::bigint,1,true,0 FROM pg_catalog.pg_roles
                WHERE rolname IN ('fw_primary_reader','fw_standby_reader');
              INSERT INTO public.fw_route_tenant_marker VALUES
                (1,1,'initial','primary tenant private'),
                (2,2,'foreign','unrelated tenant private');
              GRANT SELECT (id,tenant_id,label) ON public.fw_route_tenant_marker
                TO fw_primary_reader,fw_standby_reader;
              GRANT SELECT (tenant_id,login_name,login_oid,active) ON public.fw_tenant_bindings
                TO fw_primary_reader,fw_standby_reader
            """)
        call([pg/"pg_basebackup","-D",data("standby"),"-h",root/"primary-local","-p",str(ports["primary"]),
              "-U","fw_wal","--no-password","-R","-X","stream","--checkpoint=fast"],timeout=70)
        configure("standby")
        cleanup.callback(stop,"standby")
        start("standby"); catch_up()
        for label in labels:
            role = "fw_"+label+"_reader"
            if sql(label,f"""SELECT has_table_privilege('{role}','public.fw_route_marker','SELECT')
               AND NOT has_table_privilege('{role}','public.fw_route_marker','INSERT,UPDATE,DELETE,TRUNCATE')
               AND NOT has_schema_privilege('{role}','public','CREATE') AND NOT rolsuper AND NOT rolreplication
               AND NOT rolcreaterole AND NOT rolcreatedb AND NOT rolbypassrls FROM pg_roles WHERE rolname='{role}'""") != "t":
                raise RuntimeError("Unsafe reader grants")
        route("collapsed")
        sql("standby","SELECT pg_wal_replay_pause()")
        sql("primary","SELECT pg_switch_wal()")
        wait("standby","SELECT pg_get_wal_replay_pause_state()='paused'")
        sql("primary", "INSERT INTO public.fw_route_marker VALUES(2)" +
            ("; INSERT INTO public.fw_deploy_marker VALUES(2)" if deploy else "") +
            ("; INSERT INTO public.fw_route_tenant_marker VALUES(3,1,'later','later private')" if installed else ""))
        committed = lsn()
        wait("standby",f"SELECT pg_last_wal_receive_lsn() >= '{committed}'::pg_lsn")
        if sql("standby",f"SELECT pg_last_wal_replay_lsn() < '{committed}'::pg_lsn") != "t":
            raise RuntimeError("Standby replay was not held")
        route("paused")
        if installed:
            route("tenant_paused")
        if deploy:
            config = deploy_config("paused", committed)
            before = {label: offset(label) for label in labels}
            check = subprocess.run([deploy, "--check-config"], input=config, cwd=root, env=env,
                                   capture_output=True, text=True, timeout=10)
            assert check.returncode == 0 and check.stderr == ""
            assert json.loads(check.stdout) == {"schema_version": 1, "operation": "check-config", "valid": True}
            if any(offset(label) != before[label] for label in labels):
                raise RuntimeError("Offline configuration check connected to a fixture endpoint")
            deployment(config, refused="authorization", authorized=False)
            deployment(config + "database=postgres\n", refused="configuration")
            deployment("x" * 8193, refused="configuration")
            deployment(config.replace("standby_floor=0\n", "standby_floor=1\n"), refused="configuration")
            deployment(config.replace("standby_role=fw_standby_reader\n",
                                      "standby_role=fw_primary_reader\n"), refused="configuration")
            deployment(config.replace("database=postgres\n", "database=_postgres\n"), refused="configuration")
            for label in labels:
                if offset(label) != before[label]:
                    raise RuntimeError("Rejected probe connected to a fixture endpoint")
            deployment(config, phase="paused")
            deployment(config.replace("phase=paused\n", "phase=caught_up\n"), refused="standby_observation")
            # Both endpoints still have the expected booleans and WAL fences.
            # The independent standby must identify the same baseline row.
            sql("primary", "UPDATE public.fw_deploy_marker SET witness=gen_random_uuid() WHERE id=1")
            deployment(config, refused="standby_observation")
        sql("standby","SELECT pg_wal_replay_resume()"); catch_up()
        route("caught_up")
        if deploy:
            deployment(config.replace("phase=paused\n", "phase=caught_up\n"), phase="caught_up")
            deployment(config, refused="standby_observation")
            with_primary = config.replace("phase=paused\n", "phase=caught_up\n")
            # Keep both rows and the original fence visible on a running standby.
            # Only the later marker value differs while commit application lags.
            delay_config = data("standby") / "postgresql.auto.conf"
            original = delay_config.read_text()
            try:
                delay_config.write_text(original + "recovery_min_apply_delay='60s'\n")
                sql("standby", "SELECT pg_reload_conf()")
                wait("standby", "SELECT current_setting('recovery_min_apply_delay')::interval = interval '60 seconds'")
                sql("primary", "UPDATE public.fw_deploy_marker SET witness=gen_random_uuid() WHERE id=2")
                changed = lsn()
                wait("standby", f"SELECT pg_last_wal_receive_lsn() >= '{changed}'::pg_lsn")
                state = sql("standby", f"""SELECT marker AND replay_state='not paused'
                    AND replayed::pg_lsn >= '{committed}'::pg_lsn AND replayed::pg_lsn < '{changed}'::pg_lsn
                    FROM public.fw_deploy_route_status""")
                witness = "SELECT witness FROM public.fw_deploy_marker WHERE id=2"
                if state != "t" or sql("standby", witness) == sql("primary", witness):
                    raise RuntimeError("Delayed standby did not isolate the marker value at the accepted fence")
                deployment(with_primary, refused="standby_observation")
            finally:
                delay_config.write_text(original)
                sql("standby", "SELECT pg_reload_conf()")
            catch_up()
            deployment(with_primary, phase="caught_up")
            sql("primary", "GRANT UPDATE (id) ON public.fw_deploy_marker TO fw_primary_reader")
            try:
                deployment(with_primary, refused="primary_observation")
            finally:
                sql("primary", "REVOKE UPDATE (id) ON public.fw_deploy_marker FROM fw_primary_reader")
            for privilege in ("SELECT (id) ON public.fw_deploy_marker",
                              "SELECT ON public.fw_deploy_route_status",
                              "SELECT (marker) ON public.fw_deploy_route_status",
                              "USAGE ON SCHEMA public",
                              "CONNECT ON DATABASE postgres"):
                sql("primary", f"GRANT {privilege} TO fw_primary_reader WITH GRANT OPTION")
                try:
                    deployment(with_primary, refused="primary_observation")
                finally:
                    sql("primary", f"REVOKE GRANT OPTION FOR {privilege} FROM fw_primary_reader")
            sql("primary", """CREATE ROLE fw_probe_group NOLOGIN;
                CREATE ROLE fw_probe_nested NOLOGIN;
                GRANT fw_probe_nested TO fw_probe_group WITH INHERIT FALSE, SET TRUE;
                GRANT fw_probe_group TO fw_primary_reader WITH INHERIT FALSE, SET TRUE""")
            try:
                deployment(with_primary, phase="caught_up")
                sql("primary", "GRANT UPDATE (id) ON public.fw_deploy_marker TO fw_probe_nested")
                deployment(with_primary, refused="primary_observation")
                sql("primary", "GRANT fw_probe_nested TO fw_probe_group WITH SET FALSE")
                deployment(with_primary, phase="caught_up")
            finally:
                sql("primary", """REVOKE UPDATE (id) ON public.fw_deploy_marker FROM fw_probe_nested;
                    DROP ROLE fw_probe_group, fw_probe_nested""")
            sql("primary", "GRANT SELECT (marker) ON public.fw_deploy_route_status TO fw_standby_reader WITH GRANT OPTION")
            try:
                catch_up()
                deployment(with_primary, refused="standby_observation")
            finally:
                sql("primary", "REVOKE GRANT OPTION FOR SELECT (marker) ON public.fw_deploy_route_status FROM fw_standby_reader")
            catch_up()
            deployment(with_primary, phase="caught_up")
            print("Configured read-only deployment probe verified both replay phases and refused divergent marker values, stale expectations, "
                  "unauthorized execution, invalid floors, column writes and delegable fixture privileges.", flush=True)
        print("Distinct verified read-only principals observed committed primary data and demonstrably paused then caught-up physical replay.",flush=True)

        if installed:
            for label in labels:
                role = "fw_" + label + "_reader"
                privileges = sql(label, f"""SELECT has_column_privilege('{role}','public.fw_route_tenant_marker','label','SELECT')
                  AND NOT has_column_privilege('{role}','public.fw_route_tenant_marker','private_value','SELECT')
                  AND NOT has_any_column_privilege('{role}','public.fw_route_tenant_marker','SELECT WITH GRANT OPTION')
                  AND NOT has_any_column_privilege('{role}','public.fw_tenant_bindings','SELECT WITH GRANT OPTION')
                  AND NOT has_table_privilege('{role}','public.fw_route_tenant_marker','INSERT,UPDATE,DELETE,TRUNCATE')
                  AND NOT has_any_column_privilege('{role}','public.fw_route_tenant_marker','INSERT,UPDATE')
                  AND NOT has_table_privilege('{role}','public.fw_tenant_bindings','INSERT,UPDATE,DELETE,TRUNCATE')
                  AND NOT has_any_column_privilege('{role}','public.fw_tenant_bindings','INSERT,UPDATE')
                  AND relrowsecurity AND relforcerowsecurity
                  FROM pg_catalog.pg_class WHERE oid='public.fw_route_tenant_marker'::regclass""")
                if privileges != "t" or sql(label, """SELECT count(*) FROM public.fw_route_tenant_marker
                                                     WHERE tenant_id=2""") != "1":
                    raise RuntimeError("Tenant RLS fixture or least-privilege grant is missing")
            route("tenant_caught_up")

            sql("standby", "SELECT pg_wal_replay_pause()")
            sql("primary", "SELECT pg_switch_wal()")
            wait("standby", "SELECT pg_get_wal_replay_pause_state()='paused'")
            sql("primary", """UPDATE public.fw_tenant_bindings SET active=false
                               WHERE login_name IN ('fw_primary_reader','fw_standby_reader')""")
            revoked = lsn()
            wait("standby", f"SELECT pg_last_wal_receive_lsn() >= '{revoked}'::pg_lsn")
            if sql("standby", f"SELECT pg_last_wal_replay_lsn() < '{revoked}'::pg_lsn") != "t":
                raise RuntimeError("Standby replay crossed the tenant revocation barrier")
            route("tenant_revocation_paused")
            sql("standby", "SELECT pg_wal_replay_resume()")
            catch_up()
            route("tenant_revoked")
            print("Installed PQ readers enforced forced tenant RLS and restricted projections; "
                  "the paused standby saw its own previously authorized rows until revocation replayed.",
                  flush=True)

        # Deliberately crossed network targets must fail before releasing client proof.
        pos = {label:offset(label) for label in labels}
        try:
            port_binding("primary",ports["standby"]); port_binding("standby",ports["primary"])
            route("both_failed",ports["standby"],ports["primary"])
        finally:
            for label in labels: port_binding(label,ports[label])
        for label in labels:
            if any(observed(label,pos[label],token) for token in
                   ("FWPQ client certificate path checked","FWPQ certificate role authorized","fw_route_guard")):
                raise RuntimeError("Swapped endpoint received client proof or application query")

        # A stock TLS client explicitly offers the other reader's real certificate.
        # It knows the correct target DNS name and role, so endpoint identity alone passes.
        for chosen,other in (("primary","standby"),("standby","primary")):
            begin = offset(chosen)
            params = b"user\0fw_"+chosen.encode()+b"_reader\0database\0postgres\0\0"
            first = struct.pack("!II",len(params)+8,196608)+params
            received = subprocess.run([client_ssl/"bin/openssl","s_client","-quiet","-tls1_3","-groups","MLKEM768",
                "-sigalgs","mldsa65","-ciphersuites","TLS_AES_256_GCM_SHA384","-alpn","postgresql","-verify_return_error",
                "-CAfile",server_ca(chosen)+".pem","-servername",chosen+".db.test","-verify_hostname",chosen+".db.test",
                "-cert",other+"-client.pem","-key",other+"-client.key","-connect",f"127.0.0.1:{ports[chosen]}"],
                cwd=root,env=env,input=first+b"X"+struct.pack("!I",4),capture_output=True,timeout=8)
            if received.stdout or not received.returncode or observed(chosen,begin,"FWPQ certificate role authorized"):
                raise RuntimeError("Crossed reader credential was not denied during TLS")

        if installed:
            pos1 = offset("primary")
            route("rotate")
            if observed("primary",pos1,"fw_route_guard"):
                raise RuntimeError("Revoked standby request fell back")
            for label in labels:
                wait(label,"SELECT count(*) = 0 FROM pg_stat_activity WHERE usename LIKE 'fw_%_reader'")
            print("Installed routes kept independent certificates through warmup rejection, rotation and standby revocation.",flush=True)
            restart_with_floor()
        else:
            pos1,pos2 = offset("primary"),offset("standby")
            route("lost_ack")
            if not observed("primary",pos1,"fw_route_guard") or observed("standby",pos2,"fw_route_guard"):
                raise RuntimeError("Lost read-only COMMIT acknowledgement caused fallback")
            print("Wrong reader credentials were refused during TLS. Lost read-only COMMIT acknowledgement returned Database without a standby query.",flush=True)

        stop("standby")
        pos1 = offset("primary")
        route("failed_standby")
        if observed("primary",pos1,"fw_route_guard"): raise RuntimeError("Standby loss fell back to primary")
        start("standby"); catch_up()
        route("caught_up")
        sql("primary","REVOKE SELECT ON public.fw_route_guard FROM fw_standby_reader"); catch_up()
        pos1 = offset("primary")
        route("failed_standby")
        if observed("primary",pos1,"fw_route_guard"): raise RuntimeError("Authorization failure fell back")
        sql("primary","GRANT SELECT ON public.fw_route_guard TO fw_standby_reader"); catch_up()

        stop("primary")
        pos2 = offset("standby")
        route("failed_primary")
        if observed("standby",pos2,"fw_route_guard"): raise RuntimeError("Cold primary loss fell back to standby")
        start("primary"); catch_up()

        warm = subprocess.Popen(argv("warm_transition"),cwd=root,env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL,text=True,bufsize=1)
        def expect_line(value):
            if not select.select([warm.stdout],[],[],7)[0] or warm.stdout.readline().strip()!=value:
                raise RuntimeError("Warm transition barrier failed")
        try:
            expect_line("warmed")
            stop("primary")
            pos2 = offset("standby")
            warm.stdin.write("lost\n"); warm.stdin.flush(); expect_line("primary_lost")
            if observed("standby",pos2,"fw_route_guard"): raise RuntimeError("Primary loss fell back to standby")
            pos2 = offset("standby")
            call([pg/"pg_ctl","-D",data("standby"),"-w","-t","12","promote"],timeout=16)
            wait("standby","SELECT NOT pg_is_in_recovery()")
            result,_ = warm.communicate("promoted\n",timeout=10)
            if warm.returncode or result.strip()!="routed": raise RuntimeError("Warm promoted endpoint accepted")
            if not observed("standby",pos2,"pg_is_in_recovery") or observed("standby",pos2,"fw_route_guard"):
                raise RuntimeError("Wrong business query on promoted server")
        finally:
            if warm.poll() is None: warm.kill(); warm.wait(timeout=3)
        denied = subprocess.run([pg/"psql","-XqAtw","-v","ON_ERROR_STOP=1","-v","VERBOSITY=sqlstate",
            "-h",root/"standby-local","-p",str(ports["standby"]),"-U","fw_admin","-d","postgres","-c",
            "SET ROLE fw_standby_reader; INSERT INTO public.fw_route_marker VALUES (3)"],
            cwd=root,env=env,capture_output=True,text=True,timeout=8)
        if not denied.returncode or "42501" not in denied.stderr or sql("standby","SELECT count(*) FROM public.fw_route_marker") != "2":
            raise RuntimeError("Promoted reader acquired write privilege")
        stop("standby")
        route("both_failed")
        print("Swapped SAN, lost primary or standby, and denied standby grant caused no fallback. A live promoted endpoint was refused before its business query.",flush=True)

if __name__ == "__main__":
    main()
