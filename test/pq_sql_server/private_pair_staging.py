"""Exercise the installed v3 staging refusal on an owned PG19 process."""
import base64
import hashlib
import shutil
import socket


def anchor_spki(owned, ssl):
    roots = []
    for fixture in ("server-ca", "clients", "other-ca"):
        public = owned / (fixture + ".spki.pem")
        der = owned / (fixture + ".spki.der")
        ssl("x509", "-in", owned / (fixture + ".pem"), "-pubkey", "-noout", "-out", public)
        ssl("pkey", "-pubin", "-in", public, "-outform", "DER", "-out", der)
        roots.append(hashlib.sha384(der.read_bytes()).hexdigest())
    return roots


def staged_private_pair(owned, data, sockets, log, run, ssl, projection, native_policy, config, start, port):
    roots = anchor_spki(owned, ssl)
    for fixture, target in (("server-ca", "server"), ("clients", "client"), ("other-ca", "wal-client")):
        anchor = data / f"fw-pq-{target}-anchor.der"
        shutil.copyfile(owned / (fixture + ".der"), anchor)
        anchor.chmod(0o600)

    snapshot_path = data / "fw-pq-private-pair.conf"
    snapshot_path.touch(mode=0o600)
    snapshot_pin, enrollment, snapshot = run([projection, str(port), *roots]).stdout.split("\n", 2)
    assert hashlib.sha384(snapshot.encode()).hexdigest() == snapshot_pin
    assert snapshot.splitlines()[1] == f"enrollment_sha384={enrollment}"

    def refuse(message, *, text=snapshot, pin=None, approved=enrollment, version=3):
        if pin is None:
            pin = hashlib.sha384(text.encode()).hexdigest()
        snapshot_path.write_text(text)
        native_policy.write_text(f"version={version}\nprivate_pair_sha384={pin}\nenrollment_sha384={approved}\n")
        previous = log.stat().st_size
        run(start, success=False)
        assert message in log.read_bytes()[previous:].decode(), message
        assert not (data / "postmaster.pid").exists()
        assert not (sockets / f".s.PGSQL.{port}").exists()
        with socket.socket() as check:
            check.settimeout(2)
            assert check.connect_ex(("127.0.0.1", port)) != 0

    refuse("FWPQ private-pair authorization refused", pin="0" * 96)
    refuse("FWPQ private-pair staged policy refused", approved="0" * 96)
    refuse("FWPQ private-pair staged policy refused", text=snapshot + "standby_address=10.40.1.5\n")
    refuse("FWPQ private-pair staged policy refused",
           text=snapshot.replace(f"primary_port={port}\n", "primary_port=0\n"))
    refuse("FWPQ private-pair staged policy refused",
           text=snapshot.replace("standby_address=10.40.1.3", "standby_address=127.0.0.1"))
    refuse("FWPQ private-pair staged policy refused",
           text=snapshot.replace("sql_role=fw_guard_reader", "sql_role=fw_wal_receiver"))
    refuse("FWPQ private-pair staged anchor refused",
           text=snapshot.replace(f"wal_client_ca_spki={roots[2]}", f"wal_client_ca_spki={'f' * 96}"))
    refuse("FWPQ private-pair staged server identity refused",
           text=snapshot.replace("server_dns=wal-primary.db.test", "server_dns=other.db.test"))
    refuse("FWPQ private-pair staged policy verified; listening disabled", pin=snapshot_pin)
    server_certificate = owned / "wal-server.pem"
    server_certificate.chmod(0o644)
    chain = server_certificate.read_bytes()
    root = (owned / "server-ca.pem").read_bytes()
    der = base64.b64decode(b"".join(chain.splitlines()[1:-1]), validate=True)
    unconsumed_der = (b"-----BEGIN CERTIFICATE-----\n" + base64.encodebytes(der + b"extra")
                      + b"-----END CERTIFICATE-----\n")
    original = config.read_text()
    staged_certificate = owned / "staged-server.pem"

    def contents(material):
        staged_certificate.write_bytes(material)
        staged_certificate.chmod(0o644)

    try:
        config.write_text(original.replace(str(server_certificate), str(staged_certificate)))
        staged_certificate.symlink_to(server_certificate)
        refuse("FWPQ private-pair staged server identity refused", pin=snapshot_pin)
        staged_certificate.unlink()
        for invalid in (b"x" * (262144 + 1), chain + root + root, unconsumed_der,
                        chain + b"unparsed trailing input\n",
                        chain + b"-----BEGIN CERTIFICATE-----\ninvalid\n-----END CERTIFICATE-----\n"):
            contents(invalid)
            refuse("FWPQ private-pair staged server identity refused", pin=snapshot_pin)
        contents(chain + root)
        refuse("FWPQ private-pair staged policy verified; listening disabled", pin=snapshot_pin)
        staged_certificate.chmod(0o666)
        refuse("FWPQ private-pair staged server identity refused", pin=snapshot_pin)
    finally:
        config.write_text(original)
    refuse("FWPQ private-pair active listener refused", pin=snapshot_pin, version=4)
    standby_projection = (
        "version=5\nenrollment_sha384=" + enrollment + "\n"
        "standby_address=172.30.249.11\napp_address=172.30.249.12\n"
        f"standby_port={port}\nsystem_identifier=123\nserver_dns=wal-primary.db.test\n"
        f"server_ca_spki={roots[0]}\nreader_role=qualification_replica\nreader_database=postgres\n"
        f"reader_cn=qualification-replica\nreader_ca_spki={roots[1]}\n"
    )
    standby_snapshot = data / "fw-pq-standby-reader.conf"
    standby_snapshot.write_text(standby_projection)
    standby_snapshot.chmod(0o600)
    standby_pin = hashlib.sha384(standby_projection.encode()).hexdigest()
    native_policy.write_text(f"version=5\nstandby_reader_sha384={standby_pin}\nenrollment_sha384={enrollment}\n")
    previous = log.stat().st_size
    run(start, success=False)
    assert "FWPQ standby reader listener refused" in log.read_bytes()[previous:].decode()
    assert not (data / "postmaster.pid").exists()
    assert not (sockets / f".s.PGSQL.{port}").exists()
    print("Installed staged guard verified approved v3 identities and refused before binding either socket.")
