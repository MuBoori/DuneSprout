"""Check the pinned OpenSSL release against its upstream publication data."""

from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
import gzip
import io
from pathlib import Path
import re
import sys
import tarfile
import subprocess
import tempfile
import provision_native as native
from advisory_source import AuditError, fetch, load_json
import zlib


API = "https://api.github.com/repos/openssl/release-metadata"
ARCHIVE = "https://codeload.github.com/openssl/release-metadata/tar.gz"
PIN_FILE = Path(__file__).resolve().parents[1] / "config" / "native-dependencies.json"
REVIEWED_DATE = datetime(2026, 12, 1, 16, 35, 22, tzinfo=timezone.utc)
MINIMUM_RECORDS = 313
HEAD_FRESHNESS = timedelta(minutes=15)
PUBLICATION_FRESHNESS = timedelta(days=120)
CLOCK_SKEW = timedelta(minutes=2)
JSON_LIMIT = 256 * 1024
ARCHIVE_LIMIT = 4 * 1024 * 1024
EXPANDED_LIMIT = 16 * 1024 * 1024
REVISION = re.compile(r"[0-9a-f]{40}")
CVE_RECORD = re.compile(r"(CVE-[0-9]{4}-[0-9]{4,12})\.json")
VERSION = re.compile(r"(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})(-dev)?")
LEGACY = re.compile(r"(?:[012]\.[0-9]+\.[0-9]+(?:[a-z]+|-beta[0-9]+|-cvs)?|fips-1\.[0-9]+\.[0-9]+)")
STATUS = ("affected", "unaffected")


def version_tuple(text):
    match = VERSION.fullmatch(text) if isinstance(text, str) else None
    if match is None:
        raise AuditError("unsupported OpenSSL version format")
    major, minor, patch, development = match.groups()
    return int(major), int(minor), int(patch), int(development is None)


def pinned_version(pins):
    try:
        patch = pins["openssl"]
        release, source, checksum = patch["version"], patch["url"], patch["sha256"]
    except (KeyError, TypeError) as exc:
        raise AuditError("missing OpenSSL source pin") from exc
    version = version_tuple(release)
    expected = f"https://github.com/openssl/openssl/releases/download/openssl-{release}/openssl-{release}.tar.gz"
    if (version[:2] != (3, 5) or not version[3] or source != expected or
            not isinstance(checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", checksum)):
        raise AuditError("unreviewed OpenSSL source or release line")
    return version


def head_revision(payload, headers, now):
    try:
        date = parsedate_to_datetime(headers["Date"])
        age = int(headers.get("Age", "0"))
        sha = payload["sha"]
        date_text = payload["commit"]["committer"]["date"]
        committed = datetime.strptime(date_text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        url = payload["url"]
    except (KeyError, TypeError, ValueError, OverflowError) as exc:
        raise AuditError("missing or invalid upstream metadata identity or timestamp") from exc
    if (date.tzinfo is None or not -CLOCK_SKEW <= now - date <= HEAD_FRESHNESS or
            not 0 <= age <= HEAD_FRESHNESS.total_seconds()):
        raise AuditError("upstream metadata response is stale or future-dated")
    if committed < max(REVIEWED_DATE, now - PUBLICATION_FRESHNESS):
        raise AuditError("upstream metadata publication is stale")
    if committed > now + CLOCK_SKEW:
        raise AuditError("upstream metadata publication is future-dated")
    if not isinstance(sha, str) or not REVISION.fullmatch(sha) or url != f"{API}/commits/{sha}":
        raise AuditError("unexpected upstream metadata revision identity")
    return sha


def covers(entry, pinned):
    fields = {"status", "version", "versionType", "lessThan", "lessThanOrEqual"}
    if not isinstance(entry, dict) or entry.keys() - fields or entry.get("status") not in STATUS:
        raise AuditError("unsupported advisory version entry")
    ends = [name for name in ("lessThan", "lessThanOrEqual") if name in entry]
    raw_lower = entry.get("version")
    kind = entry.get("versionType")
    if len(ends) > 1 or (ends and kind is None):
        raise AuditError("ambiguous advisory range")
    raw_upper = entry[ends[0]] if ends else None
    if kind == "custom":
        # The upstream feed uses custom spellings for pre-3.x and old FIPS releases.
        legacy = [raw_lower, raw_upper] if ends else [raw_lower]
        if all(isinstance(text, str) and LEGACY.fullmatch(text) for text in legacy):
            return False
    if kind not in (None, "semver"):
        raise AuditError("unsupported advisory version scheme")
    lower = version_tuple(raw_lower)
    if not ends:
        return pinned == lower
    upper = version_tuple(raw_upper)
    if ends[0] == "lessThan":
        # The published feed has an empty half-open 3.1 interval. An empty
        # interval for the reviewed line requires manual validation.
        if upper < lower or (upper == lower and lower[:2] == pinned[:2]):
            raise AuditError("invalid exclusive advisory range")
        return lower <= pinned < upper
    if upper < lower:
        raise AuditError("invalid inclusive advisory range")
    return lower <= pinned <= upper


def affects(record, cve, pinned):
    try:
        cna = record["containers"]["cna"]
        metadata = record["cveMetadata"]
        if (record["dataType"] != "CVE_RECORD" or record["dataVersion"] not in ("5.0", "5.1") or
                metadata["cveId"] != cve or metadata["state"] != "PUBLISHED" or
                cna["providerMetadata"]["shortName"] != "openssl"):
            raise AuditError("unexpected upstream CVE identity")
        affected = cna["affected"]
        if not isinstance(affected, list) or not affected:
            raise AuditError("missing OpenSSL product entries")
        found = False
        for product in affected:
            if (product["vendor"], product["product"]) not in (
                    ("OpenSSL", "OpenSSL"), ("OpenSSL Projects", "OpenSSL Library")):
                raise AuditError("unexpected product in OpenSSL advisory")
            default, entries = product["defaultStatus"], product["versions"]
            if default not in STATUS or not isinstance(entries, list) or not entries:
                raise AuditError("unknown OpenSSL advisory version status")
            matches = {entry["status"] for entry in entries if covers(entry, pinned)}
            if len(matches) > 1:
                raise AuditError("conflicting OpenSSL advisory version status")
            found = found or "affected" in (matches or {default})
        return found
    except (KeyError, TypeError) as exc:
        raise AuditError("malformed OpenSSL advisory entry") from exc


def check_release_support(record, now):
    try:
        end = datetime.strptime(record["3.5"]["eol"], "%d %b %Y").date()
    except (KeyError, TypeError, ValueError) as exc:
        raise AuditError("missing OpenSSL 3.5 support metadata") from exc
    if end <= now.date():
        raise AuditError("OpenSSL 3.5 is outside its upstream support period")


def verify_reference(record, fix):
    refs = record["containers"]["cna"].get("references")
    name = "3.5.11 git commit"
    if (not isinstance(refs, list) or any(not isinstance(ref, dict) for ref in refs)
            or [ref for ref in refs if ref.get("name") == name] != [
                {"name": name, "tags": ["patch"], "url": native.patch_url(fix).removesuffix(".patch")}]):
        raise AuditError("upstream backport reference changed or missing")


def uncovered(findings, fixes):
    covered = {fix["cve"] for fix in fixes["patches"]}
    if covered - set(findings):
        raise AuditError("reviewed OpenSSL advisory disappeared or changed range")
    return sorted(set(findings) - covered)


def verify_source(pins, fixes):
    # A reference alone cannot establish that the patch applies to this tarball.
    with tempfile.TemporaryDirectory() as directory:
        stage = Path(directory)
        source = native.Source("openssl", extension="tar.gz", **pins["openssl"])
        archive = native.obtain_archive(source, stage, None)
        native.patch_openssl(native.unpack(source, archive, stage), None, fixes)


def scan(data, revision, pinned, now, *, minimum_records=MINIMUM_RECORDS, repairs=None):
    seen = set()
    findings = []
    checked_support = False
    prefix = f"release-metadata-{revision}/"
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as compressed:
            body = compressed.read(EXPANDED_LIMIT + 1)
        if len(body) > EXPANDED_LIMIT:
            raise AuditError("expanded upstream metadata exceeds byte limit")
        with tarfile.open(fileobj=io.BytesIO(body), mode="r:") as archive:
            for member in archive:
                if archive.pax_headers.get("comment") != revision:
                    raise AuditError("upstream archive does not identify the selected revision")
                if member.name == prefix[:-1] and member.isdir():
                    continue
                if not member.name.startswith(prefix):
                    raise AuditError("unexpected path outside upstream archive root")
                path = member.name[len(prefix):]
                if path != "data.json" and (not path.startswith("secjson/") or path == "secjson/statements.json"):
                    continue
                match = CVE_RECORD.fullmatch(path.removeprefix("secjson/"))
                if (path != "data.json" and match is None) or not member.isfile() or member.size > JSON_LIMIT:
                    raise AuditError("unexpected advisory archive entry")
                if path in seen:
                    raise AuditError("duplicate advisory archive entry")
                seen.add(path)
                with archive.extractfile(member) as content:
                    record = load_json(content.read())
                if path == "data.json":
                    check_release_support(record, now)
                    checked_support = True
                else:
                    cve = match[1]
                    try:
                        if affects(record, cve, pinned):
                            findings.append(cve)
                            if repairs and cve in repairs:
                                verify_reference(record, repairs[cve])
                    except AuditError as exc:
                        raise AuditError(f"{cve}: {exc}") from exc
    except (tarfile.TarError, OSError, EOFError, zlib.error) as exc:
        raise AuditError("invalid upstream metadata archive") from exc
    count = len(seen) - int(checked_support)
    if not checked_support or count < minimum_records:
        raise AuditError("missing reviewed OpenSSL advisory coverage")
    return count, sorted(findings)


def run(pins, now):
    pinned = pinned_version(pins)
    version = ".".join(map(str, pinned[:3]))
    payload, headers = fetch(f"{API}/commits/main", "application/json", JSON_LIMIT)
    revision = head_revision(load_json(payload), headers, now)
    snapshot, _ = fetch(f"{ARCHIVE}/{revision}", "application/x-gzip", ARCHIVE_LIMIT)
    fixes = native.backports(pins) if "openssl_backports" in pins else None
    repairs = {fix["cve"]: fix for fix in fixes["patches"]} if fixes else {}
    count, findings = scan(snapshot, revision, pinned, now, repairs=repairs)
    if fixes:
        findings = uncovered(findings, fixes)
        verify_source(pins, fixes)
        version = native.OPENSSL_BUILD
        for cve, fix in repairs.items():
            print(f"{cve}: verified upstream backport {fix['commit']}")
    print(f"OpenSSL {version}: checked {count} upstream records at {revision}")
    if findings:
        for cve in findings:
            print(f"OpenSSL {version} is affected by {cve}", file=sys.stderr)
        return 1
    print("No unresolved OpenSSL advisory" if fixes else "No matching OpenSSL advisory")
    return 0


def main():
    if len(sys.argv) != 1:
        print("Run scripts/openssl_advisories.py without arguments to check the repository pin", file=sys.stderr)
        return 2
    try:
        return run(load_json(PIN_FILE.read_bytes()), datetime.now(timezone.utc))
    except (ValueError, OSError, subprocess.CalledProcessError, tarfile.TarError) as exc:
        print(f"OpenSSL advisory audit unavailable: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
