"""Offline controls for the OpenSSL advisory gate."""

from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
from email.message import Message
from email.utils import format_datetime
import gzip
from http.client import HTTPResponse, IncompleteRead
import io
import json
from pathlib import Path
import sys
import tarfile
import unittest
from unittest.mock import MagicMock, Mock, patch
from urllib.error import HTTPError, URLError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import advisory_source
import openssl_advisories as audit


NOW = datetime(2026, 12, 5, 12, tzinfo=timezone.utc)
SHA = "a" * 40
CVE = "CVE-2026-95692"
ZERO = "0" * 64


def advisory(versions, *, cve=CVE, default="unaffected", provider="openssl"):
    return {"dataType": "CVE_RECORD", "dataVersion": "5.1",
            "cveMetadata": {"cveId": cve, "state": "PUBLISHED"},
            "containers": {"cna": {"providerMetadata": {"shortName": provider},
                                  "affected": [{"vendor": "OpenSSL", "product": "OpenSSL",
                                                "defaultStatus": default, "versions": versions}]}}}


def interval(lower="3.5.0", upper="3.5.10", *, upper_key="lessThan", **changes):
    return {"version": lower, upper_key: upper, "status": "affected", "versionType": "semver"} | changes


def pins(version="3.5.10"):
    return {"openssl": {"version": version, "sha256": ZERO,
                        "url": ("https://github.com/openssl/openssl/releases/download/"
                                f"openssl-{version}/openssl-{version}.tar.gz")}}


def head(when=NOW - timedelta(days=3), *, sha=SHA):
    return {"sha": sha, "url": f"{audit.API}/commits/{sha}",
            "commit": {"committer": {"date": when.strftime("%Y-%m-%dT%H:%M:%SZ")}}}


def response_headers(when=NOW, *, age=None):
    headers = Message()
    headers["Date"] = format_datetime(when, usegmt=True)
    if age is not None:
        headers["Age"] = age
    return headers


def snapshot(*, sha=SHA, record=None, minimum=1, eol="08 Apr 2030"):
    if record is None:
        record = advisory([interval()])
    path = f"release-metadata-{sha}"
    tar = io.BytesIO()
    with tarfile.open(fileobj=tar, mode="w", format=tarfile.PAX_FORMAT, pax_headers={"comment": sha}) as archive:
        entries = [("data.json", {"3.5": {"eol": eol}})]
        for suffix in range(minimum - 1):
            cve = f"CVE-2025-{1000 + suffix}"
            entries.append((f"secjson/{cve}.json", advisory([interval("3.0.0", "3.0.20")], cve=cve)))
        entries.append((f"secjson/{CVE}.json", record))
        for name, value in entries:
            data = json.dumps(value).encode()
            member = tarfile.TarInfo(f"{path}/{name}")
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))
    return gzip.compress(tar.getvalue())


class Versions(unittest.TestCase):
    def test_library_name_change_keeps_exact_vendor_and_product_pairs(self):
        record = advisory([interval(upper="3.5.11")])
        product = record["containers"]["cna"]["affected"][0]
        product.update(vendor="OpenSSL Projects", product="OpenSSL Library")
        self.assertTrue(audit.affects(record, CVE, audit.pinned_version(pins())))
        self.assertFalse(audit.affects(record, CVE, audit.pinned_version(pins("3.5.11"))))
        for vendor, name in (("OpenSSL", "OpenSSL Library"), ("OpenSSL Projects", "OpenSSL"),
                             ("Other", "OpenSSL Library"), ("OpenSSL Projects", "Other")):
            product.update(vendor=vendor, product=name)
            with self.assertRaises(audit.AuditError):
                audit.affects(record, CVE, audit.pinned_version(pins()))

    def test_pinned_source_and_numeric_exclusive_boundary(self):
        match = advisory([interval()])
        self.assertTrue(audit.affects(match, CVE, audit.pinned_version(pins("3.5.9"))))
        self.assertFalse(audit.affects(match, CVE, audit.pinned_version(pins())))
        later_start = advisory([interval("3.5.8", "3.5.10")])
        self.assertFalse(audit.affects(later_start, CVE, audit.pinned_version(pins("3.5.7"))))
        wrong_source = pins()
        wrong_source["openssl"]["url"] = "https://example.org/openssl-3.5.10.tar.gz"
        with self.assertRaises(audit.AuditError):
            audit.pinned_version(wrong_source)

    def test_inclusive_and_development_boundaries(self):
        version = audit.pinned_version(pins())
        inclusive = advisory([interval(upper_key="lessThanOrEqual")])
        self.assertTrue(audit.affects(inclusive, CVE, version))
        development = advisory([interval(upper="3.5.11-dev")])
        self.assertTrue(audit.affects(development, CVE, version))
        self.assertFalse(audit.affects(development, CVE, audit.pinned_version(pins("3.5.11"))))

    def test_unrelated_legacy_and_other_release_lines(self):
        versions = [interval("1.1.1", "1.1.1zg", versionType="custom"),
                    interval("fips-1.1.1", "fips-1.1.2", versionType="custom"),
                    interval("3.1.1", "3.1.1"), interval("3.4.0", "3.4.8"),
                    interval("4.0.0", "4.0.4")]
        self.assertFalse(audit.affects(advisory(versions), CVE, audit.pinned_version(pins())))

    def test_unsupported_ambiguity_fails_closed(self):
        version = audit.pinned_version(pins())
        malformed = [advisory([interval(versionType="custom")]),
                     advisory([interval(changes=[])]),
                     advisory([interval("3.5.10", "3.5.10")]),
                     advisory([interval("3.5.10", "3.5.9")]),
                     advisory([interval()], provider="other"),
                     advisory([interval()], cve="CVE-2026-95691"),
                     advisory([interval()], default="unknown"),
                     advisory([interval(upper="3.5.11"), interval(upper="3.5.12", status="unaffected")])]
        for record in malformed:
            with self.subTest(record=record), self.assertRaises(audit.AuditError):
                audit.affects(record, CVE, version)


class Source(unittest.TestCase):
    def test_transient_open_retries_same_request_once(self):
        url = f"{audit.API}/commits/main"
        response = MagicMock(status=200)
        response.__enter__.return_value = response
        response.geturl.return_value = url
        response.headers = Message()
        response.headers["Content-Type"] = "application/json"
        response.read.return_value = b"{}"
        for failure in (TimeoutError(), URLError(TimeoutError()),
                        HTTPError(url, 503, "untrusted", Message(), io.BytesIO())):
            with self.subTest(failure=type(failure)), patch("time.sleep") as delay, \
                    patch.object(advisory_source, "build_opener") as opener:
                attempt = opener.return_value.open
                attempt.side_effect = [failure, response]
                self.assertEqual(audit.fetch(url, "application/json", 2)[0], b"{}")
                self.assertEqual(attempt.call_count, 2)
                self.assertEqual(attempt.call_args_list[0], attempt.call_args_list[1])
                delay.assert_called_once()

    def test_failed_opens_are_bounded_and_redacted(self):
        url = f"{audit.API}/commits/main"
        for code, wait, calls in ((403, None, 1), (429, None, 1), (503, "90", 1), (502, None, 2)):
            headers = Message()
            if wait:
                headers["Retry-After"] = wait
            with self.subTest(code=code), patch("time.sleep"), \
                    patch.object(advisory_source, "build_opener") as opener:
                attempt = opener.return_value.open
                attempt.side_effect = [HTTPError(url, code, "untrusted", headers, io.BytesIO())
                                       for _ in range(calls)]
                with self.assertRaisesRegex(audit.AuditError, f"HTTP {code}") as error:
                    audit.fetch(url, "application/json", 2)
                self.assertNotIn("untrusted", str(error.exception))
                self.assertEqual(attempt.call_count, calls)

    def test_json_parser_refuses_duplicate_and_nonstandard_input(self):
        for body in (b'{"sha":1,"sha":2}', b'{"number":NaN}', b"<html>"):
            with self.subTest(body=body), self.assertRaises(audit.AuditError):
                audit.load_json(body)

    def test_incomplete_download_maps_to_source_failure(self):
        url = f"{audit.API}/commits/main"
        response = Mock(status=200)
        response.geturl.return_value = url
        response.headers.get_content_type.return_value = "application/json"
        response.read.side_effect = IncompleteRead(b"", 1)
        opener = Mock()
        opener.open.return_value = MagicMock()
        opener.open.return_value.__enter__.return_value = response
        with patch.object(advisory_source, "build_opener", return_value=opener):
            with self.assertRaisesRegex(audit.AuditError, "fetch upstream metadata"):
                audit.fetch(url, "application/json", 1024)
        opener.open.assert_called_once()

    def test_bounded_read_checks_declared_length(self):
        # A bounded HTTPResponse.read() can return cleanly on early EOF.
        url = f"{audit.API}/commits/main"
        for lengths, accepted in (([], True), (["2"], True), (["002"], True), (["2, 2"], True),
                                  (["2", "02"], True), (["3"], False), (["2", "3"], False), (["-2"], False), ([""], False)):
            with self.subTest(lengths=lengths):
                fields = "".join(f"Content-Length: {length}\r\n" for length in lengths)
                raw = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n{fields}\r\n{{}}"
                socket = Mock()
                socket.makefile.return_value = io.BytesIO(raw.encode("ascii"))
                response = HTTPResponse(socket)
                response.begin()
                response.url = url
                with patch.object(advisory_source, "build_opener") as opener:
                    opener.return_value.open.return_value = response
                    if accepted:
                        self.assertEqual(audit.fetch(url, "application/json", 1024)[0], b"{}")
                    else:
                        with self.assertRaises(audit.AuditError):
                            audit.fetch(url, "application/json", 1024)

    def test_head_rejects_stale_cache_bad_source_and_future_time(self):
        self.assertEqual(audit.head_revision(head(), response_headers(), NOW), SHA)
        stale = response_headers(NOW - timedelta(hours=1))
        bad = [(head(), stale), (head(), response_headers(age="1800")),
               (head(), response_headers(NOW + timedelta(hours=1))),
               (head(when=NOW - timedelta(days=30)), response_headers()),
               (head(when=NOW + timedelta(hours=1)), response_headers()),
               (head() | {"url": "https://example.org/fake"}, response_headers()),
               (head(sha="a" * 41), response_headers())]
        for payload, headers in bad:
            with self.subTest(payload=payload, headers=headers), self.assertRaises(audit.AuditError):
                audit.head_revision(payload, headers, NOW)

    def test_fresh_http_response_cannot_extend_stale_publication(self):
        committed = NOW - timedelta(days=2)
        last_acceptable = committed + timedelta(days=120)
        first_stale = last_acceptable + timedelta(seconds=1)
        metadata = head(when=committed)
        self.assertEqual(audit.head_revision(metadata, response_headers(last_acceptable), last_acceptable), SHA)
        with self.assertRaisesRegex(audit.AuditError, "publication is stale"):
            audit.head_revision(metadata, response_headers(first_stale), first_stale)

    def test_archive_identity_count_and_release_support(self):
        version = audit.pinned_version(pins())
        self.assertEqual(audit.scan(snapshot(), SHA, version, NOW, minimum_records=1), (1, []))
        self.assertEqual(audit.scan(snapshot(), SHA, audit.pinned_version(pins("3.5.9")), NOW,
                                    minimum_records=1), (1, [CVE]))
        invalid = [(snapshot(sha="b" * 40), 1), (snapshot(), 2),
                   (snapshot(eol="01 Dec 2026"), 1), (b"broken gzip", 1)]
        for data, minimum in invalid:
            with self.subTest(minimum=minimum), self.assertRaises(audit.AuditError):
                audit.scan(data, SHA, version, NOW, minimum_records=minimum)

    def test_backports_require_the_exact_upstream_fix(self):
        fix = {"cve": CVE, "commit": SHA}
        ref = {"tags": ["patch"], "name": "3.5.11 git commit",
               "url": "https://github.com/openssl/openssl/commit/" + SHA}
        record = advisory([interval(upper="3.5.11")])
        self.assertTrue(audit.affects(record, CVE, audit.pinned_version(pins())))
        for refs in ([], [ref | {"url": ref["url"] + "0"}], [ref | {"tags": []}],
                     [ref | {"name": "3.6.3 git commit"}], [ref, ref]):
            record["containers"]["cna"]["references"] = refs
            with self.assertRaises(audit.AuditError):
                audit.verify_reference(record, fix)
        record["containers"]["cna"]["references"] = [ref]
        audit.verify_reference(record, fix)

    def test_new_and_disappearing_advisories_block_backports(self):
        fixes = {"patches": [{"cve": CVE, "commit": SHA}]}
        self.assertEqual(audit.uncovered([CVE, "CVE-2026-98765"], fixes), ["CVE-2026-98765"])
        with self.assertRaises(audit.AuditError):
            audit.uncovered([], fixes)

    def test_gate_refuses_findings_and_source_failure(self):
        fixed = snapshot(minimum=audit.MINIMUM_RECORDS)
        replies = [(json.dumps(head()).encode(), response_headers()), (fixed, Message())]
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.object(audit, "fetch", side_effect=replies) as source, redirect_stdout(stdout):
            self.assertEqual(audit.run(pins(), NOW), 0)
        self.assertIn("No matching OpenSSL advisory", stdout.getvalue())
        self.assertEqual([call.args[0] for call in source.call_args_list],
                         [f"{audit.API}/commits/main", f"{audit.ARCHIVE}/{SHA}"])
        with patch.object(audit, "fetch", side_effect=replies), redirect_stdout(stdout), redirect_stderr(stderr):
            self.assertEqual(audit.run(pins("3.5.9"), NOW), 1)
        self.assertIn(CVE, stderr.getvalue())
        with patch.object(audit, "fetch", side_effect=audit.AuditError("source unavailable")):
            with self.assertRaises(audit.AuditError):
                audit.run(pins(), NOW)

    def test_cli_reports_source_failure_as_unavailable(self):
        with (patch.object(sys, "argv", ["openssl_advisories.py"]),
              patch.object(audit, "fetch", side_effect=audit.AuditError("source unavailable")),
              redirect_stderr(io.StringIO()) as error):
            self.assertEqual(audit.main(), 2)
        self.assertIn("advisory audit unavailable: source unavailable", error.getvalue())


if __name__ == "__main__":
    unittest.main()
