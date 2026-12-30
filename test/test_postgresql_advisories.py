"""Offline regression tests for the pinned PostgreSQL source audit."""
from datetime import date, datetime, timezone
from email.message import Message
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import postgresql_advisories as audit


def table(*rows):
    return ("<table><thead><tr>" + "".join(f"<th>{h}</th>" for h in audit.HEADINGS) +
            "</tr></thead><tbody>" + "".join(rows) + "</tbody></table>").encode()


def advisory(cve, affected="16, 15", fixed="16.16, 15.20", component="client"):
    return (f'<tr><td><a href="/support/security/{cve}/">{cve}</a></td>'
            f'<td>{affected}</td><td>{fixed}</td><td>{component}<br/>7.1</td>'
            '<td>upstream description</td></tr>')


CVE = "CVE-2026-120154"
SECOND = "CVE-2026-120153"


class AuditTests(unittest.TestCase):
    def test_server_and_client_fix_boundaries(self):
        html = table(advisory(CVE), advisory(SECOND, fixed="16.15, 15.19", component="core server"))
        self.assertEqual(audit.assess("15.20", html, {CVE: "15.20", SECOND: "15.19"}, latest_minor=21), (2, []))
        self.assertEqual(audit.assess("15.19", html, {CVE: "15.20", SECOND: "15.19"}, latest_minor=21), (2, [CVE]))
        self.assertEqual(audit.assess("15.9", html, {CVE: "15.20", SECOND: "15.19"}, latest_minor=21), (2, sorted([CVE, SECOND])))

    def test_unknown_cve_is_checked_and_missing_baseline_fails(self):
        html = table(advisory(CVE), advisory(SECOND, fixed="16.17, 15.21"))
        self.assertEqual(audit.assess("15.20", html, {CVE: "15.20"}, latest_minor=21), (2, [SECOND]))
        with self.assertRaises(audit.AuditError):
            audit.assess("15.20", table(advisory(SECOND)), {CVE: "15.20"}, latest_minor=21)

    def test_bad_tables_and_ambiguous_boundaries(self):
        good = table(advisory(CVE))
        for html in (b"<html></html>", good[:-8], good+good, table(advisory(CVE), advisory(CVE)),
                     good.replace(b"<th>Fixed", b"<th>Something"),
                     table(advisory(CVE, fixed="16.16")), table(advisory(CVE, fixed="16.16, 15.20, 15.1")),
                     table(advisory(CVE, affected="16")), table(advisory(CVE, fixed="16.16, unknown")),
                     good.replace(b'/security/CVE', b'/elsewhere/CVE')):
            with self.subTest(html=html[:40]), self.assertRaises(audit.AuditError):
                audit.assess("15.20", html, {CVE: "15.20"}, latest_minor=21)

    def test_feed_disagreement_and_historical_regression(self):
        with self.assertRaises(audit.AuditError):
            audit.assess("15.20", table(advisory(CVE)), {CVE: "15.20"}, latest_minor=19)
        with self.assertRaises(audit.AuditError):
            audit.assess("15.19", table(advisory(CVE, fixed="16.15, 15.19")),
                         {CVE: "15.20"}, latest_minor=20)

    def test_source_pin(self):
        version = "15.20"
        pin = dict(version=version, sha256="a"*64,
                   url="https://ftp.postgresql.org/pub/source/v15.20/postgresql-15.20.tar.bz2")
        self.assertEqual(audit.pin_version({"postgresql": pin}), version)
        for change in [{"url":"https://invalid.example/pg"}, {"version":"15.020"}, {"version":"19.0"},
                       {"sha256":None}]:
            with self.assertRaises(audit.AuditError):
                audit.pin_version({"postgresql":pin | change})

    def test_supported_and_published_pin(self):
        row = dict(major="15", latestMinor="20", supported=True, eolDate="2027-11-11", relDate="2026-11-12")
        today = date(2026, 12, 5)
        audit.check_release("15.19", [row], today)
        for rows in ([], [row,row], [row | {"supported": False}], [row | {"supported": 1}],
                     [row | {"latestMinor": "18"}], [row | {"relDate":"2027-01-01"}],
                     [row | {"eolDate":"2026-12-01"}], [row | {"relDate":"20261112"}]):
            with self.assertRaises(audit.AuditError):
                audit.check_release("15.19", rows, today)

    def test_fresh_metadata(self):
        now = datetime(2026, 12, 5, 12, tzinfo=timezone.utc)
        fresh = {"Date": "Sat, 05 Dec 2026 11:30:00 GMT", "Age": "1800"}
        audit.check_fresh(fresh, now)
        for headers in ({}, fresh | {"Age":"garbage"}, fresh | {"Age":"86401"},
                        fresh | {"Date":"Thu, 03 Dec 2026 11:30:00 GMT"},
                        fresh | {"Date":"Sun, 06 Dec 2026 11:30:00 GMT"}):
            with self.assertRaises(audit.AuditError):
                audit.check_fresh(headers, now)

    def test_duplicate_http_freshness_fields(self):
        now = datetime(2026, 12, 5, 12, tzinfo=timezone.utc)
        for duplicated in ["Age", "Date"]:
            headers = Message()
            headers["Date"] = "Sat, 05 Dec 2026 11:30:00 GMT"
            headers["Age"] = "1800"
            headers[duplicated] = headers[duplicated]
            with self.assertRaises(audit.AuditError):
                audit.check_fresh(headers, now)


if __name__ == "__main__":
    unittest.main()
