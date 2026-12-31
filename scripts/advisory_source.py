"""Read bounded upstream advisory data over HTTPS without redirects."""
from http.client import HTTPException
import json
import time
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener


class AuditError(ValueError):
    pass


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise AuditError("unexpected redirect from upstream metadata endpoint")


def _open(request):
    # Retry only before a body is admitted. Keep the URL, redirect policy
    # and all response checks identical. Never print a server-supplied reason.
    opener = build_opener(NoRedirect())
    for attempt in range(2):
        try:
            return opener.open(request, timeout=20)
        except HTTPError as exc:
            exc.close()
            if (attempt or exc.code not in (500, 502, 503, 504)
                    or exc.headers is None or "Retry-After" in exc.headers):
                raise AuditError(f"could not fetch upstream metadata (HTTP {exc.code})") from exc
        except (TimeoutError, URLError) as exc:
            if attempt or not isinstance(getattr(exc, "reason", exc), TimeoutError):
                raise
        time.sleep(2)


def fetch(url, content_type, limit):
    request = Request(url, headers={"Accept": content_type, "Accept-Encoding": "identity",
                                    "Cache-Control": "no-cache", "User-Agent": "framework-native-advisory-audit"})
    try:
        with _open(request) as response:
            if (response.status != 200 or response.geturl() != url or
                    response.headers.get_content_type() != content_type):
                raise AuditError("unexpected upstream metadata response")
            data = response.read(limit + 1)
            if len(data) > limit:
                raise AuditError("upstream metadata response exceeds byte limit")
            actual_length = str(len(data))
            for header in response.headers.get_all("Content-Length", []):
                for value in header.split(","):
                    length = value.strip(" \t")
                    if not length or (length.lstrip("0") or "0") != actual_length:
                        raise AuditError("upstream metadata content length mismatch")
            return data, response.headers
    except (HTTPException, OSError) as exc:
        raise AuditError("could not fetch upstream metadata") from exc


def load_json(data):
    def unique_fields(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise AuditError("duplicate JSON field in advisory input")
        return result

    def reject_constant(_):
        raise AuditError("nonstandard JSON constant in advisory input")

    try:
        return json.loads(data, object_pairs_hook=unique_fields, parse_constant=reject_constant)
    except AuditError:
        raise
    except (ValueError, RecursionError) as exc:
        raise AuditError("invalid JSON advisory input") from exc
