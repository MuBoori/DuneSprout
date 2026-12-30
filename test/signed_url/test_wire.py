"""Exercise signed admission through the real HTTP/1.1 listener."""
from pathlib import Path
import sys
import tempfile

from wire_support import listener, request


def tamper(link, field, value):
    path, query = link.split("?", 1)
    parts = dict(p.split("=", 1) for p in query.split("&"))
    parts[field] = value
    order = ["v", "kid", "jti", "iat", "exp", "sig"] if "jti" in parts else ["v", "kid", "iat", "exp", "sig"]
    return path + "?" + "&".join(f"{k}={parts[k]}" for k in order)


def check_once(port, links):
    def status(target, **options):
        code, headers, body = request(port, target, **options)
        assert headers.get("cache-control") == "no-store"
        capability = target.split("sig=", 1)[1][:32] if "sig=" in target else None
        if capability:
            assert capability.encode() not in body
            assert all(capability not in value for value in headers.values())
        return code, headers, body

    assert status(links["once-ok"])[0::2] == (200, b"once")
    assert status(links["once-down"])[0::2] == (503, b"Service unavailable")
    # Positive control: a hook-signed canonical jti passes screening (200 / consume's 503).
    assert status(links["once-jti-canonical"])[0::2] == (200, b"once")
    assert status(links["once-jti-canonical-down"])[0::2] == (503, b"Service unavailable")
    # A correctly signed non-canonical jti is refused by screening, before consume runs.
    for label in ("once-jti-noncanonical", "once-jti-noncanonical-down"):
        assert status(links[label])[0::2] == (403, b"Forbidden"), f"signed non-canonical jti admitted: {label}"
    code, headers, _ = status(links["once-ok"], method="HEAD")
    assert code == 405 and headers.get("allow") == "GET", (code, headers)
    jti = links["once-ok"].split("jti=", 1)[1].split("&", 1)[0]
    assert len(jti) == 43
    other = ("A" if jti[0] != "A" else "B") + jti[1:]
    forged = [tamper(links["once-ok"], "jti", other),
              tamper(links["once-ok"], "jti", jti[:42] + chr(ord(jti[42]) + 1)),  # non-canonical tail bits
              tamper(links["once-ok"], "jti", jti[:42]),
              tamper(links["once-ok"], "jti", jti + "A"),
              tamper(links["once-ok"], "v", "1"),
              tamper(links["once-ok"], "v", "3"),
              tamper(links["once-ok"], "kid", "key-new"),
              tamper(links["once-ok"], "iat", "10001"),
              tamper(links["once-ok"], "exp", "10061"),
              links["once-ok"].replace("/once-ok?", "/once-down?", 1),
              links["once-ok"].split("&jti=", 1)[0] + "&" + links["once-ok"].split("&jti=", 1)[1].split("&", 1)[1],
              links["v1-on-once"].replace("/index?", "/once-ok?", 1),
              links["v2-on-reusable"]] + [links[label] for label in
              ("once-audience", "once-origin", "once-purpose", "once-expired", "once-future")]
    sig = links["once-ok"].split("sig=", 1)[1]
    forged.append(tamper(links["once-ok"], "sig", ("B" if sig[0] == "A" else "A") + sig[1:]))
    for target in forged:
        code, _, body = status(target)
        assert (code, body) == (403, b"Forbidden"), f"forged single-use link admitted with status {code}"


def qualify(executable, log_path):
    with listener(executable, log_path) as (port, links):
        def expect(target, status, content, **options):
            code, headers, body = request(port, target, **options)
            assert code == status and body == content, f"unexpected redacted signed response status {code}"
            assert headers.get("cache-control") == "no-store"
            assert headers.get("referrer-policy") == "no-referrer"
            assert "location" not in headers and "set-cookie" not in headers
            if "sig=" in target:
                capability = target.split("sig=", 1)[1][:32]
                assert capability.encode() not in body
                assert all(capability not in value for value in headers.values())

        expect(links["numeric"], 200, b"7")
        expect(links["numeric"], 200, b"7")
        expect(links["slug"], 200, b"yearly-review")
        expect(links["static"], 200, b"index")
        expect(links["new"], 200, b"current key")
        expect(links["rollback"], 200, b"before clock rollback")
        expect(links["rollback"], 403, b"Forbidden")
        expect(links["final-expiry"], 403, b"Forbidden")
        for label in ("expired", "future", "old", "audience", "origin", "bound", "name", "purpose"):
            expect(links[label], 403, b"Forbidden")
        path, query = links["numeric"].split("?", 1)
        signature_head, signature = query.split("&sig=", 1)
        changed = ("B" if signature[0] == "A" else "A") + signature[1:]
        for tampered in (path, path + "?", "/notes/8?" + query,
                         path + "?" + signature_head + "&sig=" + changed,
                         path + "?" + query.replace("exp=10060", "exp=10061"),
                         path + "?" + query.replace("iat=10000", "iat=010000"),
                         path + "?" + query.replace("v=1", "v=2"),
                         path + "?" + query.replace("key-old", "key-new"),
                         path + "?" + query.replace("key-old", "%6bey-old"),
                         path + "?" + query + "&exp=10060",
                         path + "?" + query + "=",
                         path + "?" + "&".join(reversed(query.split("&")))):
            expect(tampered, 403, b"Forbidden")
        expect("/notes/07?" + query, 404, b"Not found")
        expect("/notes/%37?" + query, 400, b"Invalid request target")
        direct = f"127.0.0.1:{port}"
        other = f"127.0.0.1:{65534 if port == 65535 else port+1}"
        expect(links["numeric"], 400, b"Invalid HTTP request",
               headers={"Host": "outside.example", "X-Forwarded-Host": direct, "Forwarded": f"host={direct}"})
        expect(links["origin"], 403, b"Forbidden",
               headers={"Host": direct, "X-Forwarded-Host": other, "Forwarded": f"host={other}"})
        expect(links["numeric"], 200, b"7", headers={"X-Forwarded-Host": "outside.example"})
        expect(links["numeric"], 405, b"Method not allowed", method="POST")
        check_once(port, links)
        expect("/health", 200, b"healthy")
        expect("/health?" + "x" * 8200, 431, b"Headers too large")
    with log_path.open("rb") as source:
        records = source.read(16385)
    assert 0 < len(records) <= 16384, "missing or oversized structured log capture"
    assert b"source=http" in records and b"event=started" in records and b"event=returned" in records
    assert b"sig=" not in records and b"/notes" not in records and b"key-old" not in records
    for link in links.values():
        assert link.split("sig=", 1)[1][:32].encode() not in records
    print("Signed routes verified over HTTP, including final expiry, rollback, and bearer log redaction.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="fw-signed-wire-") as directory:
        qualify(str(Path(sys.argv[1]).resolve()), Path(directory) / "events")
