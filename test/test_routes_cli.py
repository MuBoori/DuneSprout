"""Discover the exact effective registry without runtime services."""
import json
import os
import subprocess
import sys


def command(*args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_")}
    return subprocess.run([sys.argv[1], "routes", *args], env=env, capture_output=True,
                          text=True, timeout=5)


rows = [("home", "GET", "/", "public", "Framework demonstration"),
        ("accounts.home", "GET", "/account", "protected", "accounts.authenticated"),
        ("accounts.inbox.home", "GET", "/account/inbox", "protected", "accounts.authenticated"),
        *[("accounts.inbox."+name, "POST", "/account/inbox/"+name, "protected", "accounts.authenticated")
          for name in ("page","preview","read","request","status")],
        ("accounts.inbox.resources", "GET", "/account/inbox/resources", "protected", "accounts.authenticated"),
        ("health", "GET", "/health", "public", "Explicit liveness endpoint"),
        ("accounts.login.form", "GET", "/login", "public", "Account sign-in form"),
        ("accounts.login.submit", "POST", "/login", "protected", "accounts.anonymous"),
        ("localized.title", "GET", "/localized", "public", "Localized framework title"),
        ("accounts.logout", "POST", "/logout", "protected", "accounts.authenticated"),
        ("private", "GET", "/private", "protected", "authentication-not-configured")]
entries = [{"name": name, "method": method, "path": path,
            "access": {"kind": kind, ("reason" if kind == "public" else "policy"): detail},
            "csrf": "required" if method == "POST" else "safe_method"}
           for name, method, path, kind, detail in rows]
rows.sort(key=lambda row: row[2])
entries.sort(key=lambda row: row["path"])
next(row for row in entries if row["name"] == "accounts.inbox.resources")["query"] = {
    "kind": "json_api", "encoding": "percent_encoded", "unknown_parameters": "reject",
    "duplicate_parameters": "reject", "max_bytes": 4096, "primary_type": "notices",
    "fields": [{"type": "deliveries", "names": ["status", "template"]}, {"type": "notice-templates", "names": []}, {"type": "notices", "names": ["content", "delivery", "state"]}],
    "includes": ["delivery", "delivery.template"],
}
next(row for row in entries if row["name"] == "localized.title")["language_preferences"] = {
    "header": "accept-language", "max_bytes": 256, "max_ranges": 16,
    "field_occurrences": "combine_in_order", "invalid_ranges": "ignore",
    "duplicate_ranges": "highest_quality_zero_excludes", "over_limit": "ignore_header",
}
for _ in range(2):
    result = command("--json")
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {"schema_version": 1, "operation": "routes", "ok": True,
                                         "data": {"manifest_version": 11, "routes": entries}}
    result = command()
    assert result.returncode == 0 and result.stdout == "".join(
        f"{method} {path} [{kind}: {detail}]\n" for _, method, path, kind, detail in rows)
assert "--json" in command("--help=plain").stdout
bad = command("--unknown", "--json")
assert bad.returncode != 0 and not bad.stdout and "--unknown" in bad.stderr
conflict = subprocess.run([sys.argv[2], "conflict"], capture_output=True, text=True, timeout=3)
assert conflict.returncode == 2 and not conflict.stderr
assert json.loads(conflict.stdout) == {"schema_version": 1, "operation": "routes", "ok": False,
                                      "error": {"code": "invalid_route_registry", "message": "Invalid route registry"}}
quoted = subprocess.check_output([sys.argv[2], "quoted"], text=True, timeout=3)
assert json.loads(quoted)["data"]["routes"][1]["access"] == {"kind": "public", "reason": r'Read "quoted", \ and <plain>'}

grouped = subprocess.run([sys.argv[2], "grouped"], capture_output=True, text=True, timeout=3)
assert grouped.returncode == 0 and not grouped.stderr
view = json.loads(grouped.stdout)["data"]
assert view["manifest_version"] == 8
assert set(entry["name"] for entry in view["routes"]) == {
    "workspace.reports." + suffix for suffix in ("index", "item", "page", "private", "change")
}
route = {entry["name"].removeprefix("workspace.reports."): entry for entry in view["routes"]}
assert route["index"]["path"] == "/work/reports"
assert route["item"]["path"] == "/work/reports/items/{item_id}"
assert route["item"]["access"] == {"kind": "public", "reason": "Numbered report"}
assert route["item"]["path_parameter"]["name"] == "item_id"
assert route["page"]["query"]["kind"] == "numbered_page"
assert route["private"]["access"] == route["change"]["access"] == {
    "kind": "protected", "policy": "reports.member"
}
assert route["change"]["path"] == "/work/reports/change" and route["change"]["csrf"] == "required"
assert route["private"]["path"] == "/work/reports/private" and route["private"]["csrf"] == "safe_method"

stale = subprocess.run([sys.argv[2], "grouped-conflict"], capture_output=True, text=True, timeout=3)
assert stale.returncode == 2 and not stale.stderr and json.loads(stale.stdout) == json.loads(conflict.stdout)
