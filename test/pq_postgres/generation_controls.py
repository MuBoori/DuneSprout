"""Regressions for immutable generation admission. Uses only synthetic identities."""
import hashlib
import json
import math
import os
import select
import struct
import subprocess

MAGIC = b"FWPQG001"


def bundle(epoch, address, port, dns, login, database, cn, server_ca, client_ca, leaf, key):
    fields = [s.encode("ascii") for s in (address, dns, login, database, cn)]
    return MAGIC + struct.pack("!QH", epoch, port) + b"".join(
        struct.pack("!I", len(value)) + value for value in [*fields, server_ca, client_ca, leaf, key])


def admission(work, helper, env, material):
    socket_dir = work / "admission"
    socket_dir.mkdir(mode=0o700)
    source = work / "admission.bundle"

    def attempt(data, success=False, approved=None, permissions=0o600):
        source.write_bytes(data)
        source.chmod(permissions)
        digest = hashlib.sha384(data).hexdigest() if approved is None else approved
        argv = [helper, socket_dir, source, digest, "1", "fw_driver", "postgres"]
        with subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            if not select.select([proc.stdout], [], [], 5)[0]:
                raise RuntimeError("Missing generation decision")
            ready = proc.stdout.read(1)
            stdout, stderr = proc.communicate(timeout=4)
            if (ready == b"R") != success or stdout or stderr or proc.returncode != (0 if success else 2):
                raise RuntimeError("Incorrect generation admission")
        if os.path.lexists(socket_dir/".s.PGSQL.5432"):
            raise RuntimeError("Rejected generation left an endpoint")

    def encode(**changes):
        return bundle(**(material | changes))

    attempt(encode(), success=True)
    for data in (encode()[:-1], encode() + b"x", encode(epoch=0), encode(epoch=2),
                 encode(dns="*.test"), encode(database="other"), encode(login="other"),
                 encode(address="localhost"), encode(address="127.0.0.01"), encode(address="224.0.0.1"),
                 encode(port=0), encode(key=material["key"][:-1]), encode(cn="wrong"),
                 encode(client_ca=material["server_ca"]), encode(server_ca=material["client_ca"]), encode(leaf=material["server_ca"])):
        attempt(data)
    attempt(encode(), approved="0" * 96)
    attempt(encode(), permissions=0o644)


def real_postgres(work, env, ssl, sql, issue, probe, helper, port, *, benchmark=False):
    """Exercise the installed code path through a live PostgreSQL 19 certificate login."""
    import shutil
    from time import monotonic, sleep

    issue("new-server-root", "new-server-root")
    issue("new-server", "db", "new-server-root", "serverAuth")
    issue("new-client", "framework-driver", "client-root", "clientAuth")
    ssl("pkcs8", "-topk8", "-nocrypt", "-in", "new-client.key", "-outform", "DER", "-out", "new.pk8")
    raw = lambda name: (work/name).read_bytes()
    directory = (work / "generations").resolve()
    directory.mkdir(mode=0o700)
    shared = dict(address="127.0.0.1", port=port, dns="db.test", login="fw_driver", database="postgres",
                  cn="framework-driver", client_ca=raw("client-root.der"))
    old = shared | dict(server_ca=raw("server-root.der"), leaf=raw("client.der"), key=raw("credentials/identity.pk8"))
    new = shared | dict(server_ca=raw("new-server-root.der"), leaf=raw("new-client.der"), key=raw("new.pk8"))

    def store(name, epoch, fields):
        data = bundle(epoch=epoch, **fields)
        path = directory / name
        path.write_bytes(data)
        path.chmod(0o600)
        return [str(path), hashlib.sha384(data).hexdigest()]

    first = store("first", 1, old)
    second = store("second", 2, new)
    damaged = store("damaged", 2, new | dict(key=old["key"]))
    withdrawn = store("withdrawn", 3, old | dict(server_ca=new["server_ca"]))
    serial = lambda name: str(int(ssl("x509","-in", name+".pem","-noout","-serial").split("=")[1],16))
    serial1, serial2 = serial("client"), serial("new-client")
    if serial1 == serial2:
        raise RuntimeError("Test certificates must be distinct")
    sql("CREATE VIEW public.fw_generation_observer AS SELECT 1::integer AS id, client_serial::text AS serial "
        "FROM pg_catalog.pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl AND session_user='fw_driver'; "
        "GRANT SELECT ON public.fw_generation_observer TO fw_driver")
    ca_db = work / "ca-index"
    ca_db.touch(mode=0o600)
    (work / "crlnumber").write_text("01\n")
    (work / "crl-config").write_text("[ca]\ndefault_ca=local\n[local]\ndatabase=ca-index\n"
        "private_key=client-root.key\ncertificate=client-root.pem\ncrlnumber=crlnumber\n"
        "default_md=default\ndefault_crl_days=2\n")
    ssl("ca","-config","crl-config","-revoke","client.pem")
    ssl("ca","-config","crl-config","-gencrl","-out","client.crl")
    third = store("third", 3, new)
    fourth = store("fourth", 4, new)
    exe = [probe,helper,directory,*first,*second,*damaged,*withdrawn,serial1,serial2,*third,*fourth]
    by_serial = ("SELECT client_serial::text FROM pg_catalog.pg_stat_ssl JOIN pg_catalog.pg_stat_activity USING(pid)"
                 " WHERE usename='fw_driver' ORDER BY client_serial")

    def sessions(permitted):
        deadline = monotonic() + 5
        while True:
            observed = sql(by_serial).splitlines()
            if permitted(observed): return
            if monotonic() >= deadline: raise RuntimeError("Unexpected independent certificate/session evidence")
            sleep(.03)

    if benchmark:
        log = work / "server.log"
        start = log.stat().st_size
        sample = subprocess.run([probe, "--benchmark", helper, directory, *first, serial1],
                                cwd=work, env=env, capture_output=True, text=True, timeout=90)
        if sample.returncode or sample.stderr:
            raise RuntimeError("Generation benchmark refused or failed")
        with log.open("rb") as observer:
            observer.seek(start)
            evidence = observer.read()
        for marker in (b"FWPQ client certificate path checked", b"FWPQ certificate role authorized"):
            if evidence.count(marker) != 35:
                raise RuntimeError("Unexpected number of authenticated PostgreSQL connections")
        sessions(lambda observed: not observed)
        measured = {"activation": [], "read": []}
        for row in sample.stdout.splitlines():
            phase, value = row.split()
            elapsed = float(value)
            if not math.isfinite(elapsed) or elapsed <= 0:
                raise RuntimeError("Invalid elapsed time")
            measured[phase].append(elapsed)
        for phase, count in (("activation", 32), ("read", 128)):
            times = sorted(measured[phase])
            if len(times) != count:
                raise RuntimeError("Missing benchmark samples")
            print(json.dumps({"phase": phase, "count": count, "p50_ms": times[(count-1)//2],
                              "p95_ms": times[math.ceil(.95*count)-1], "max_ms": times[-1]}), flush=True)

    with subprocess.Popen(exe, cwd=work, env=env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=1) as app:
        def step(tag, action):
            if not select.select([app.stdout], [], [], 18)[0] or app.stdout.readline().strip() != tag:
                app.kill()
                _, err = app.communicate(timeout=3)
                reason = next((s for s in ("wrong decision","wrong generation evidence","database unavailable",
                                           "operation refused","operator cleanup") if s in err), "missing barrier")
                raise RuntimeError("Generation control failed at "+tag+" ("+reason+")")
            action()
            app.stdin.write("continue\n")
            app.stdin.flush()

        def rotate():
            sql("ALTER SYSTEM SET ssl_cert_file='"+str(work/"new-server.pem")+"'")
            sql("ALTER SYSTEM SET ssl_key_file='"+str(work/"new-server.key")+"'")
            reload("ssl_cert_file", str(work/"new-server.pem"))

        def reload(setting, expected):
            sql("SELECT pg_reload_conf()")
            deadline = monotonic() + 4
            while sql("SHOW " + setting) != expected:
                if monotonic() >= deadline: raise RuntimeError("Server trust configuration did not reload")
                sleep(.03)

        def revoke():
            sessions(lambda s: len(s) > 0 and set(s) == {serial2})
            sql("ALTER SYSTEM SET ssl_crl_file='"+str(work/"client.crl")+"'")
            reload("ssl_crl_file", str(work/"client.crl"))

        step("replace_sources", lambda: shutil.copyfile(second[0], first[0]))
        step("rotate_server", rotate)
        step("observe_overlap", lambda: sessions(lambda s: serial1 in s and serial2 in s))
        step("revoke_certificate", revoke)
        step("observe_withdrawal", lambda: sessions(lambda s: not s))
        step("bounded_retirement", lambda: sessions(lambda s: s == [serial2]))
        result, err = app.communicate(timeout=5)
        if app.returncode or result.strip() != "qualified" or "certificate revoked" not in (work/"server.log").read_text().lower():
            raise RuntimeError("Generation authority did not finish cleanly")
    print("Verified immutable cold reconnect, failed warmups, old/new live certificate serials, "
          "server-anchor rotation, CRL rejection, pool revocation and empty backend inventory.", flush=True)


def offline_pack(work, material, packer):
    usage = subprocess.run([packer, "--client-key"], capture_output=True, text=True, timeout=6)
    if usage.returncode != 2 or usage.stdout or "--help" not in usage.stderr:
        raise RuntimeError("Packer argument diagnostic changed")
    scratch = work / "pack"
    scratch.mkdir(mode=0o700)
    names = {"server-ca":"server_ca","client-ca":"client_ca","client-cert":"leaf","client-key":"key"}
    arguments = [packer, "--address", material["address"], "--port",str(material["port"]),
                 "--dns",material["dns"],"--role",material["login"],"--database",material["database"],
                 "--client-cn",material["cn"],"--sequence",str(material["epoch"]), "--output",scratch/"packed"]
    for flag, key in names.items():
        path = scratch / flag
        path.write_bytes(material[key])
        path.chmod(0o600)
        arguments.extend(["--"+flag, path])
    original = bundle(**material)
    expected = hashlib.sha384(original).hexdigest()
    result = subprocess.run(arguments, capture_output=True, text=True, timeout=6)
    if result.returncode or result.stderr or result.stdout.strip() != expected or (scratch/"packed").read_bytes() != original:
        raise RuntimeError("Offline packer did not create the approved generation")
    if (scratch/"packed").stat().st_mode & 0o7777 != 0o600:
        raise RuntimeError("Output permissions exposed the generation")
    denied = subprocess.run(arguments, capture_output=True, text=True, timeout=6)
    if denied.returncode == 0 or denied.stdout or (scratch/"packed").read_bytes() != original:
        raise RuntimeError("Packer replaced an existing generation")

    # A refused set of credentials must never produce a bundle or approval digest.
    refused = scratch / "refused"
    arguments[arguments.index("--output") + 1] = refused
    link = scratch/"linked-key"
    link.symlink_to(scratch/"client-key")
    large = scratch/"oversized"
    large.write_bytes(bytes(32769))
    large.chmod(0o600)
    for option, replacement in (("--client-key", link), ("--client-key", large),
                                ("--client-cn", "incorrect"), ("--dns", "127.0.0.1"),
                                ("--client-key", scratch/"server-ca"),
                                ("--client-ca", scratch/"server-ca"),
                                ("--server-ca", work/"rsa-ca.der"),
                                ("--client-key", work/"rsa.pk8")):
        index = arguments.index(option) + 1
        inputs = list(arguments)
        inputs[index] = replacement
        denied = subprocess.run(inputs, capture_output=True, text=True, timeout=6)
        if denied.returncode != 1 or denied.stdout or denied.stderr != "Generation file refused\n" or refused.exists():
            raise RuntimeError("Packer published unqualified certificate or key material")

    padded = list(arguments)
    padded[padded.index("--sequence") + 1] = "+000" + str(material["epoch"])
    padded[padded.index("--port") + 1] = "00" + str(material["port"])
    read_end, write_end = os.pipe()
    os.close(read_end)
    with os.fdopen(write_end, "wb") as broken:
        published = subprocess.run(padded, stdout=broken, stderr=subprocess.PIPE, text=True, timeout=6)
    if (published.returncode != 3 or published.stderr != "Generation published; digest output failed\n"
            or refused.read_bytes() != original):
        raise RuntimeError("Lost digest output did not preserve the complete canonical bundle")
