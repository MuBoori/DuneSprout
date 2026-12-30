"""Check private-pair approval offline without exposing the submitted declaration."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema


def qualify(executable, schema_path, input_schema_path):
    fields = dict(primary_host="1"*32, standby_host="2"*32, primary_address="10.40.1.2",
                  standby_address="10.40.1.3", port="6543", system_identifier="18446744073709551615",
                  timeline="4294967295", server_dns="physical-primary.fixture.test",
                  physical_role="fw_wal_receiver", client_cn="fixture-wal", server_ca_spki="a"*96,
                  sql_client_ca_spki="b"*96, wal_client_ca_spki="c"*96, authority="standby_policy",
                  floor_reader="fw_floor_reader", endpoint_key="primary_wal", evidence="e"*96)
    order = tuple(fields)
    def pinned(declaration):
        wire = "\0".join(("framework-postgres-private-pair-v1", *(declaration[k] for k in order)))
        return dict(declaration, expected=hashlib.sha384(wire.encode("ascii")).hexdigest())

    fields = pinned(fields)
    input_schema = DiscoverySchema(json.loads(input_schema_path.read_text()))
    assert input_schema.accepts(fields)
    assert not input_schema.accepts(dict(fields, port=6543))
    assert not input_schema.accepts(dict(fields, extra="unknown"))
    body = "".join(f"{key}={value}\n" for key, value in reversed(fields.items()))
    with tempfile.TemporaryDirectory() as directory:
        def check(data, valid, *, fd=None, json_input=False):
            args = {"input": data} if fd is None else {"stdin": fd}
            command = [executable, "--check-private-pair"]
            if json_input:
                command.append("--json-input")
            p = subprocess.run(command, cwd=directory, capture_output=True,
                               text=True, timeout=5, **args)
            unavailable = fd is not None
            assert p.returncode == (1 if unavailable else 0 if valid else 2), p.returncode
            response = {"schema_version": 1, "operation": "check-private-pair"}
            response.update({"error": "input_unavailable"} if unavailable else {"valid": valid})
            output, empty = (p.stdout, p.stderr) if valid else (p.stderr, p.stdout)
            assert not empty and output.count("\n") == 1 and json.loads(output) == response
            assert DiscoverySchema(json.loads(schema_path.read_text())).accepts(response)

        check(body, True)
        payload = json.dumps(fields)
        check(payload, True, json_input=True)
        check(payload.ljust(8192), True, json_input=True)
        check(payload.ljust(8193), False, json_input=True)
        check(json.dumps(dict(reversed(fields.items()))), True, json_input=True)
        boundaries = {
            "primary_address": (
                ["10.0.0.0", "10.255.255.255", "172.16.0.0", "172.31.255.255", "192.168.255.255"],
                ["9.255.255.255", "172.15.255.255", "172.32.0.0", "192.169.0.0",
                 "10.2.00.1", "10.2.256.1", "127.0.0.1", "10.2.3.4\n"]),
            "port": (["1", "65535"], ["0", "65536", "99999", "012"]),
            "server_dns": (["1.a", "db.1-a9", "a"*63 + ".test"],
                           ["localhost", "db..test", "-db.test", "db.test-", "db.123", "a"*64 + ".test"]),
            "physical_role": (["replication_login"], ["all", "sameuser", "samerole", "samegroup", "replication"]),
        }
        for key, (accepted, rejected) in boundaries.items():
            for valid, values in [(True, accepted), (False, rejected)]:
                for value in values:
                    sample = pinned(dict(fields, **{key: value}))
                    assert input_schema.accepts(sample) == valid, (key, value)
                    check(json.dumps(sample), valid, json_input=True)
        for invalid in (dict(fields, expected="0"*96), dict(fields, port=6543),
                        dict(fields, port="06543"), dict(fields, timeline=None),
                        dict(fields, unexpected="private"), {k:v for k,v in fields.items() if k!="evidence"},
                        dict(fields, primary_address=fields["standby_address"]), [], [fields]):
            check(json.dumps(invalid), False, json_input=True)
        for invalid in (payload[:-1] + ', "expected":"' + fields["expected"] + '"}',
                        payload + "{}", payload + " " * 8193, body):
            check(invalid, False, json_input=True)
        check(payload, False)

        for bad in (body.replace("10.40.1.2", "10.40.1.5"), body.replace(fields["expected"], "0"*96),
                    body.replace("port=6543", "port=06543"), body.replace("port=6543", "port=9223372036854775807"),
                    body.replace("timeline=4294967295", "timeline=4294967296"),
                    body.replace("fw_wal_receiver", "replication"), body + "extra=untrusted\n",
                    body + "port=6543\n", body.rstrip("\n"), "x"*8193, ""):
            check(bad, False)
        fd = os.open(directory, os.O_RDONLY)
        try:
            check(None, False, fd=fd)
            check(None, False, fd=fd, json_input=True)
        finally:
            os.close(fd)
        for flags in (["--check-private-pair", "--authorized-read-only"],
                      ["--authorized-read-only", "--check-private-pair"],
                      ["--authorized-read-only", "--json-input"],
                      ["--check-private-pair", "--json-input", "--authorized-read-only"]):
            result = subprocess.run([executable, *flags], cwd=directory, input=body, text=True,
                                    capture_output=True, timeout=5)
            assert (result.returncode, result.stdout) == (2, "")
            assert json.loads(result.stderr) == {"ok": False, "stage": "authorization"}
        assert not list(Path(directory).iterdir())


if __name__ == "__main__":
    qualify(*(Path(arg).resolve() for arg in sys.argv[1:]))
