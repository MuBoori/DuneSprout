"""Run the fake sentinel sweep as a subprocess and search both streams for every sentinel encoding.

The detector (encodings, leaked) and the grant sentinels are importable: the
agent-dev-03 untrusted-content suite (test/agent_capability) sweeps every
output, server log record and audit column of its real invocations for the
bytes of each grant it presented."""
import base64
import binascii
import json
import os
import quopri
import re
import secrets
from email import quoprimime
import subprocess
import sys
from urllib.parse import quote, quote_plus

MODES = ["queue", "event", "mail", "log", "http", "console", "outbound", "process"]
CONTROLS = {"mail": "mail", "http": "http", "console": "console", "outbound": "outbound", "process": "process"}


def fresh():
    token = "tok_" + secrets.token_urlsafe(24)
    password = "Pw!" + secrets.token_urlsafe(12) + "#9"
    user_password = "Up" + secrets.token_urlsafe(12)
    query_token = secrets.token_urlsafe(18)
    url = f"https://sweep:{user_password}@example.test/reset?token={query_token}"
    values = dict(TOKEN=token, PASSWORD=password, URL=url, HEX32=secrets.token_hex(16),
                  HEX24=secrets.token_hex(12), CHAIN24=secrets.token_hex(12))
    return values, [*values.values(), user_password, query_token]


Q_SAFE = frozenset(b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-!*+/")


def quoted_printable(raw):
    """Body quoted-printable without line breaks: '=' and non-printables escaped."""
    return b"".join(b"=%02X" % byte if byte == 61 or byte < 33 or byte > 126 else bytes([byte])
                    for byte in raw)


def q_encoding(raw):
    """RFC 2047 Q text: space is '_' and everything outside the safe set is escaped."""
    return b"".join(b"_" if byte == 32 else bytes([byte]) if byte in Q_SAFE else b"=%02X" % byte
                    for byte in raw)


def json_escaped(raw):
    """The JSON string-body forms of [raw] when it is UTF-8 text: json.dumps
    with and without ASCII escaping, and every control character, quote and
    backslash written as \\u00XX (lower- and uppercase hex). A multi-line
    value copied into a JSON string carries "\\n" for its newlines, so its
    raw form is not in the stream."""
    try:
        text = raw.decode()
    except UnicodeDecodeError:
        return set()
    forms = {json.dumps(text)[1:-1].encode(), json.dumps(text, ensure_ascii=False)[1:-1].encode()}
    for spec in ("\\u%04x", "\\u%04X"):
        forms.add("".join(spec % ord(char) if ord(char) < 32 or char in '"\\' else char
                          for char in text).encode())
    return forms


def encodings(sentinel):
    """Raw, base64 and base64url at each alignment, percent, hex, quoted-printable, Q and
    JSON-escaped forms."""
    raw = sentinel if isinstance(sentinel, bytes) else sentinel.encode()
    forms = {raw, quote(sentinel, safe="").encode(), quote_plus(sentinel).encode(),
             quote(sentinel).encode(), raw.hex().encode(), raw.hex().upper().encode(),
             quoted_printable(raw), q_encoding(raw), *json_escaped(raw)}
    for offset in range(3):
        groups = (len(raw) - offset) // 3
        chunk = raw[offset:offset + 3 * groups]
        forms.add(base64.b64encode(chunk))
        forms.add(base64.urlsafe_b64encode(chunk))
    return {form for form in forms if len(form) >= 12}


def unwrapped(stream):
    """The stream with quoted-printable soft breaks and then all whitespace removed,
    so MIME line wrapping (base64 at 76 columns, QP '=' CRLF) cannot split a form."""
    return re.sub(rb"\s+", b"", re.sub(rb"=\r*\n", b"", stream))


def leaked(stream, sentinels):
    copies = [stream, unwrapped(stream)]
    folded = [copy.lower() for copy in copies]
    return [s for s in sentinels for form in encodings(s)
            if any(form in copy for copy in copies)
            or (form.lower() != form and any(form.lower() in copy for copy in folded))]


WINDOW = 48
# The lines of a grant's signed message that only that grant carries: its
# nonce line and its window. The nonce itself is recorded (spec Decision 7),
# but never after "grant=" next to another line of the grant.
SPECIFIC = (b"grant=", b"not_before_ms=", b"expires_ms=")


def grant_sentinels(grant):
    """The bytes of a presented framework.grant.v1 file that no output, log
    record or audit column may carry: the whole file; the signed message
    (every byte before the signature line) and that message without its
    first (magic) line; every pair of adjacent message lines in which one
    line is grant-specific (its nonce, not_before_ms or expires_ms line);
    the argv lines from the expires_ms line to the end of the message; and
    the signature as its base64url text and as raw bytes, whole and in every
    WINDOW-byte chunk (the last chunk ends at the signature's end), so a
    truncated copy is found too. Chunks start every WINDOW bytes, so the
    shortest contiguous copy of either that is guaranteed to contain a whole
    chunk is 2*WINDOW-1 (95) bytes; a shorter one is found only when it
    happens to cover a chunk. A grant with no signature line (unsigned
    text) has only the message sentinels.

    The nonce and issuer key ID are recorded in audit entries by design, so
    they are not sentinels on their own, and argv lines without the expires
    line are not: argv is the invocation itself, and a valid grant for the
    same argv carries the same lines."""
    text = grant if isinstance(grant, bytes) else grant.encode()
    message, separator, signature = text.partition(b"\nsignature=")
    magic = b"framework.grant.v1\n"
    assert message.startswith(magic), "not a framework.grant.v1 file"
    lines = message.split(b"\n")
    pairs = [b"\n".join(lines[i:i + 2]) for i in range(1, len(lines) - 1)
             if any(line.startswith(SPECIFIC) for line in lines[i:i + 2])]
    [expires] = [i for i, line in enumerate(lines) if line.startswith(b"expires_ms=")]
    sentinels = [text, message, message[len(magic):], *pairs, b"\n".join(lines[expires:])]
    if not separator:
        return list(dict.fromkeys(sentinels))
    raw = base64.urlsafe_b64decode(signature + b"=" * (-len(signature) % 4))
    sentinels += [signature, raw]
    for whole in (signature, raw):
        starts = [*range(0, len(whole) - WINDOW + 1, WINDOW), len(whole) - WINDOW]
        sentinels += [whole[start:start + WINDOW] for start in starts]
    return list(dict.fromkeys(sentinels))


class Detector:
    """[leaked] for many sentinels over large streams: the same result as
    leaked(stream, sentinels), computed with each sentinel's encodings
    indexed once by their first KEY bytes (every form is at least 12 bytes
    long), so a stream is scanned once per copy rather than once per form."""
    KEY = 12

    def __init__(self, sentinels):
        self.exact, self.folded = {}, {}
        for sentinel in sentinels:
            for form in encodings(sentinel):
                self.exact.setdefault(form[:self.KEY], []).append((form, sentinel))
                if form.lower() != form:
                    lower = form.lower()
                    self.folded.setdefault(lower[:self.KEY], []).append((lower, sentinel))

    def _scan(self, copy, index, found):
        step = 1 << 20
        for start in range(0, max(len(copy) - self.KEY + 1, 0), step):
            window = copy[start:start + step + self.KEY - 1]
            keys = {window[i:i + self.KEY] for i in range(len(window) - self.KEY + 1)} & index.keys()
            for key in keys:
                for form, sentinel in index[key]:
                    if form in copy:
                        found.add(sentinel)

    def leaked(self, stream):
        found = set()
        for copy in (stream, unwrapped(stream)):
            self._scan(copy, self.exact, found)
            self._scan(copy.lower(), self.folded, found)
        return sorted(found)


def wrapped_base64(raw):
    """MIME body base64: 76-column lines ending in CRLF."""
    text = base64.b64encode(raw)
    return b"".join(text[i:i + 76] + b"\r\n" for i in range(0, len(text), 76))


def soft_broken(raw):
    """Python's quoted-printable encoder (soft breaks at 76 columns), in CRLF form."""
    # quopri keeps a CRLF input line end as is; normalise every line end to CRLF once.
    return re.sub(rb"\r?\n", b"\r\n", quopri.encodestring(raw))


def q_word(raw):
    """Python's RFC 2047 Q encoded word ('_' becomes =5F)."""
    return quoprimime.header_encode(raw, charset="utf-8").encode()


def grant_self_test():
    """The detector finds every grant sentinel in every encoding, a
    truncated or partial copy of a grant (a signature prefix, the signature
    or raw signature less one byte, a slice of either, the signed message
    without its magic line, the window lines, the argv lines with the
    expires line) in every encoding, and the indexed Detector agrees with
    leaked. A stream that carries only the nonce and key ID an audit entry
    records, or another grant's message for the same argv, is not a leak."""
    def message_of(nonce, not_before):
        return ("framework.grant.v1\nissuer=framework-operator-1\ngrant=" + nonce +
                "\napplication=a\nversion=1\noperation=notes:delete\nclass=write\nenvironment=production\n"
                "installation=" + "a" * 32 + f"\nnot_before_ms={not_before}\nexpires_ms={not_before + 600000}\n"
                "uses=1\nargc=3\narg=--force\narg=7\narg=--json").encode()
    nonce = secrets.token_hex(16)
    message = message_of(nonce, 1796788159366)
    raw = secrets.token_bytes(3309)
    signature = base64.urlsafe_b64encode(raw).rstrip(b"=")
    grant = message + b"\nsignature=" + signature
    sentinels = grant_sentinels(grant)
    assert sentinels[:3] == [grant, message, message[len(b"framework.grant.v1\n"):]]
    assert signature in sentinels and raw in sentinels and len(raw) == 3309
    detector = Detector(sentinels)
    for sentinel in sentinels:
        for form in encodings(sentinel):
            for pad in (b"", b"x", b"xy"):
                sample = b"<" + pad + form + b">"
                assert leaked(sample, [sentinel]), "detector missed a grant encoding"
                assert sentinel in detector.leaked(sample), "indexed detector missed a grant encoding"
    lines = message.split(b"\n")
    # The guaranteed minimum: 2*WINDOW-1 bytes at the worst alignment (just
    # after a chunk start), of the text and of the raw signature.
    minimum = 2 * WINDOW - 1
    partial = [signature[:96], signature[:-1], signature[1:], signature[1000:1100], raw[:-1], raw[1:],
               raw[500:600], signature[1:1 + minimum], raw[1:1 + minimum], signature[WINDOW + 1:WINDOW + 1 + minimum],
               raw[2 * WINDOW + 1:2 * WINDOW + 1 + minimum],
               message[len(b"framework.grant.v1\n"):], message[len(b"framework.grant.v1\n"):-5],
               b"\n".join(lines[9:11]), b"\n".join(lines[10:]), b"\n".join(lines[1:3])]
    for copy in partial:
        for form in encodings(copy):
            for pad in (b"", b"x", b"xy"):
                sample = b"<" + pad + form + b">"
                assert leaked(sample, sentinels), ("detector missed a partial grant", len(copy))
                assert detector.leaked(sample) == sorted(set(leaked(sample, sentinels))), "detectors disagree"
    # A multi-line part of the grant inside a JSON string: the newlines are
    # "\n" (or \u000a) escapes. Slices of json.dumps of the message, of the
    # whole grant and of the window and argv lines are found.
    escaped = json.dumps(message.decode())[1:-1].encode()
    start = escaped.index(b"grant=")
    window = escaped.index(b"not_before_ms=")
    json_copies = [json.dumps(grant.decode()).encode(), escaped, escaped[start:start + 80], escaped[window:],
                   escaped[window:window + 70], json.dumps("\n".join(line.decode() for line in lines[1:3])).encode(),
                   escaped.replace(b"\\n", b"\\u000a"), escaped[start:].replace(b"\\n", b"\\u000A")]
    for copy in json_copies:
        for pad in (b"", b"x", b"xy"):
            sample = b'{"body":"' + pad + copy + b'"}'
            assert leaked(sample, sentinels), ("detector missed a JSON-escaped grant part", len(copy))
            assert detector.leaked(sample) == sorted(set(leaked(sample, sentinels))), "detectors disagree"
    recorded = f"intent|{nonce}|framework-operator-1|{1796788159366}|{1796788759366}".encode()
    assert not leaked(recorded, sentinels), "the recorded nonce and key ID are not grant bytes"
    assert not detector.leaked(recorded)
    other = message_of(secrets.token_hex(16), 1796788159999)
    assert not leaked(other, sentinels) and not detector.leaked(other), "another grant for the same argv"
    unsigned = grant_sentinels(message)
    assert unsigned[:2] == [message, message[len(b"framework.grant.v1\n"):]] and signature not in unsigned


def main(fixture):
    # The detector finds each encoding of a fresh value embedded at every offset.
    _, probes = fresh()
    for probe in probes:
        for form in encodings(probe):
            for pad in (b"", b"x", b"xy"):
                assert leaked(b"<" + pad + form + b">", [probe]), "detector missed an encoding"
        padded = base64.b64encode(b"ab" + probe.encode() + b"cd")
        assert leaked(padded, [probe]), "detector missed an embedded base64 value"

    # MIME transfer forms: each must be caught for every one of 300 fresh sentinel sets,
    # with a random-length prefix so wrapping and alignment vary.
    WRAPPED_FORMS = {"base64-76": wrapped_base64, "quoted-printable": soft_broken, "q-encoding": q_word}
    for name, encode in WRAPPED_FORMS.items():
        caught = total = 0
        for _ in range(300):
            _, probes = fresh()
            for probe in probes:
                prefix = secrets.token_bytes(secrets.randbelow(90))
                sample = b"Header: x\r\n\r\n" + encode(prefix + probe.encode() + b" tail text") + b"\r\n"
                total += 1
                caught += bool(leaked(sample, [probe]))
        assert caught == total, ("detector missed a MIME form", name, caught, total)

    for mode in MODES:
        values, sentinels = fresh()
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("SWEEP_", "FRAMEWORK_", "OCAMLRUNPARAM"))}
        env.update({f"SWEEP_{key}": value for key, value in values.items()},
                   FRAMEWORK_ENV="test", OCAMLRUNPARAM="b")
        # The doubles' own exceptions come when no descriptor is left.
        few = ["/bin/sh", "-c", 'ulimit -n 60 && exec "$0" "$1"'] if mode in ("outbound", "process") else []
        result = subprocess.run([*few, fixture, mode], env=env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=120)
        found = leaked(result.stdout, sentinels) + leaked(result.stderr, sentinels)
        assert not found, (mode, "sentinel leaked", len(found))
        lines = result.stdout.decode().splitlines()
        assert f"SWEEP {mode} complete" in lines, (mode, result.returncode, lines[-3:])
        assert result.returncode == 2 and b"Fatal error: exception" in result.stderr and b"Assertion failed" in result.stderr, \
            (mode, result.returncode)
        diagnostics = [line for line in lines if line.startswith(("DIAG ", "EXN "))]
        assert diagnostics, mode
        if mode in CONTROLS:
            assert f"CONTROL {CONTROLS[mode]}" in lines, mode
    print("No sentinel reached any fake diagnostic, exception, assertion or runner output; raw captures kept it.")


if __name__ == "__main__":
    grant_self_test()
    main(sys.argv[1])
