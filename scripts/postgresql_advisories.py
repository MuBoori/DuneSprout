"""Compare the pinned PostgreSQL source with upstream's release and security tables."""

from datetime import date, datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
from html.parser import HTMLParser
from pathlib import Path
import re
import sys

from advisory_source import AuditError, fetch, load_json


ROOT = Path(__file__).resolve().parents[1]
SERIES = "15"
ORIGIN = "https://www.postgresql.org"
HEADINGS = ["Reference", "Affected", "Fixed", "Component & CVSS v3 Base Score", "Description"]
CVE = re.compile(r"CVE-[0-9]{4}-[0-9]{4,12}")
NUMBER = r"(?:0|[1-9][0-9]{0,3})"
RELEASE = re.compile(rf"{NUMBER}\.{NUMBER}")
MAX_AGE = timedelta(days=1)


def pin_version(pins):
    try:
        pin = pins["postgresql"]
        version, url, digest = pin["version"], pin["url"], pin["sha256"]
    except (KeyError, TypeError) as exc:
        raise AuditError("invalid PostgreSQL source pin") from exc
    if (not isinstance(version, str) or not RELEASE.fullmatch(version) or version.split(".")[0] != SERIES or
            url != f"https://ftp.postgresql.org/pub/source/v{version}/postgresql-{version}.tar.bz2" or
            not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)):
        raise AuditError("unreviewed PostgreSQL source or release series")
    return version


def check_fresh(headers, now):
    try:
        dates = [value for name, value in headers.items() if name.lower() == "date"]
        ages = [value for name, value in headers.items() if name.lower() == "age"]
        if len(dates) != 1 or len(ages) > 1:
            raise ValueError
        issued = parsedate_to_datetime(dates[0])
        age = ages[0] if ages else "0"
        if not re.fullmatch(r"[0-9]{1,8}", age):
            raise ValueError
        if (issued.tzinfo is None or not -timedelta(minutes=2) <= now - issued <= MAX_AGE or
                timedelta(seconds=int(age)) > MAX_AGE):
            raise ValueError
    except (ValueError, KeyError, TypeError, OverflowError) as exc:
        raise AuditError("missing or stale upstream HTTP metadata") from exc


def check_release(version, releases, today):
    major, minor = version.split(".")
    try:
        if not isinstance(releases, list):
            raise ValueError
        row, = [row for row in releases if row["major"] == major]
        latest = row["latestMinor"]
        for name in ("relDate", "eolDate"):
            if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", row[name]):
                raise ValueError
        if (row["supported"] is not True or not re.fullmatch(NUMBER, latest) or
                int(minor) > int(latest) or not date.fromisoformat(row["relDate"]) <= today <
                date.fromisoformat(row["eolDate"])):
            raise ValueError
        return int(latest)
    except (ValueError, KeyError, TypeError) as exc:
        raise AuditError("pin is unpublished, unsupported, or absent from the release feed") from exc


class AdvisoryTables(HTMLParser):
    """Collect table cells and their links, ignoring layout and CVE prose."""
    def __init__(self):
        super().__init__()
        self.tables = []
        self.table = self.row = self.cell = None

    def handle_starttag(self, tag, attrs):
        if tag == "table":
            if self.table is not None:
                raise AuditError("nested security tables")
            self.table = []
        elif self.table is not None:
            if tag == "tr":
                if self.row is not None:
                    raise AuditError("unclosed security row")
                self.row = []
            elif tag in ("td", "th"):
                if self.row is None or self.cell is not None:
                    raise AuditError("invalid security cell")
                self.cell = (tag, [], [])
            elif tag == "a" and self.cell is not None:
                self.cell[2].append(dict(attrs).get("href"))

    def handle_data(self, data):
        if self.cell is not None:
            self.cell[1].append(data)

    def handle_endtag(self, tag):
        if self.table is None:
            return
        if tag in ("td", "th"):
            if self.cell is None or self.cell[0] != tag:
                raise AuditError("unmatched security cell")
            _, content, links = self.cell
            self.row.append((tag, " ".join("".join(content).split()), links))
            self.cell = None
        elif tag == "tr":
            if self.row is None or self.cell is not None:
                raise AuditError("incomplete security row")
            self.table.append(self.row)
            self.row = None
        elif tag == "table":
            if self.row is not None:
                raise AuditError("incomplete security table")
            self.tables.append(self.table)
            self.table = None


def assess(version, document, reviewed, *, latest_minor):
    major, minor = version.split(".")
    parser = AdvisoryTables()
    parser.feed(document.decode("utf-8"))
    parser.close()
    candidates = [table for table in parser.tables if table and
                  [(kind, text) for kind, text, _ in table[0]] == [("th", h) for h in HEADINGS]]
    if parser.table is not None or len(candidates) != 1:
        raise AuditError("missing, incomplete or ambiguous advisory table")
    fixed = {}
    for row in candidates[0][1:]:
        if len(row) != 5 or any(kind != "td" for kind, _, _ in row):
            raise AuditError("invalid advisory row shape")
        reference, affected, boundaries, _, _ = row
        ids = [link for link in reference[2] if isinstance(link, str) and link.startswith("/support/security/")]
        if len(ids) != 1:
            raise AuditError("missing or ambiguous advisory reference")
        cve = ids[0].removeprefix("/support/security/").removesuffix("/")
        if (not CVE.fullmatch(cve) or ids[0] != f"/support/security/{cve}/" or
                reference[1].split()[:1] != [cve] or cve in fixed):
            raise AuditError("invalid or duplicate CVE reference")
        branches = [item.strip() for item in affected[1].split(",")]
        releases = [item.strip() for item in boundaries[1].split(",")]
        if (len(set(branches)) != len(branches) or major not in branches or
                len(branches) != len(releases) or any(not re.fullmatch(rf"{NUMBER}(?:\.{NUMBER})?", b)
                for b in branches)):
            raise AuditError("ambiguous affected release series")
        fixes = {}
        for release in releases:
            branch, _, patch = release.rpartition(".")
            if branch not in branches or branch in fixes or not re.fullmatch(NUMBER, patch):
                raise AuditError("unrecognized fixed release boundary")
            fixes[branch] = int(patch)
        if fixes[major] > latest_minor:
            raise AuditError("advisory fix is newer than the published release feed")
        fixed[cve] = fixes[major]
    if not isinstance(reviewed, dict) or not reviewed:
        raise AuditError("missing reviewed advisory baseline")
    for cve, release in reviewed.items():
        if (cve not in fixed or not isinstance(release, str) or not RELEASE.fullmatch(release) or
                release.split(".")[0] != major or fixed[cve] < int(release.split(".")[1])):
            raise AuditError("upstream omits or lowers a reviewed advisory boundary")
    return len(fixed), sorted(cve for cve, boundary in fixed.items() if int(minor) < boundary)


def run():
    version = pin_version(load_json((ROOT / "config/native-dependencies.json").read_bytes()))
    reviewed = load_json((ROOT / f"config/postgresql-{SERIES}-reviewed-advisories.json").read_bytes())
    releases, release_headers = fetch(f"{ORIGIN}/versions.json", "application/json", 128 * 1024)
    table, table_headers = fetch(f"{ORIGIN}/support/security/{SERIES}/", "text/html", 1024 * 1024)
    now = datetime.now(timezone.utc)
    for headers in (release_headers, table_headers):
        check_fresh(headers, now)
    latest = check_release(version, load_json(releases), now.date())
    count, affected = assess(version, table, reviewed, latest_minor=latest)
    print(f"PostgreSQL {version} source: {count} upstream advisory boundaries, {len(affected)} findings")
    for cve in affected:
        print(cve)
    return 1 if affected else 0


if __name__ == "__main__":
    try:
        sys.exit(run())
    except (AuditError, OSError, UnicodeError) as error:
        print(f"PostgreSQL advisory check failed: {error}", file=sys.stderr)
        sys.exit(2)
