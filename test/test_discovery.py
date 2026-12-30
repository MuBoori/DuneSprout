"""Exercise the real inspection command and an independent compiled application."""
from copy import deepcopy
import json
import os
import re
import select
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from discovery_schema import DiscoverySchema
from test_assets_wire import published, request


def route(name, method, path, kind, detail):
    return {
        "name": name, "method": method, "path": path,
        "access": {"kind": kind, ("reason" if kind == "public" else "policy"): detail},
        "csrf": "safe_method",
    }


def command(name, effect, json_output=True, pretend=False):
    return {
        "name": name, "json_output": json_output, "effect": effect,
        "variants": [{"flag": "--pretend", "effect": "database_read"}] if pretend else [],
    }


def success(name, version, routes, migrations, commands):
    return {
        "schema_version": 1, "operation": "inspect", "ok": True,
        "data": {
            "manifest_version": 1, "application": {"name": name, "version": version},
            "routes": routes, "migrations": migrations, "commands": commands,
        },
    }


DEMO_ROUTES = [
    route("home", "GET", "/", "public", "Framework demonstration"),
    route("health", "GET", "/health", "public", "Explicit liveness endpoint"),
    route("private", "GET", "/private", "protected", "authentication-not-configured"),
]

DEMO = success("framework-demo", "0.1.0-dev", DEMO_ROUTES, [
    {"version": "20261203000001", "name": "create_notes",
     "checksum": "b4087817d0273c67fb92110a76970ddd13637623faee032fae724dfa2132bf52",
     "reversible": True},
], [
    command("inspect", "offline_read"),
    command("make:migration", "workspace_write"),
    command("migrate", "database_write", pretend=True),
    command("migrate:rollback", "database_write", pretend=True),
    command("migrate:status", "database_read"),
    command("notes:create", "database_write"),
    command("notes:delete", "database_write"),
    command("notes:find", "database_read"),
    command("notes:list", "database_read"),
    command("notes:update", "database_write"),
    command("routes", "offline_read"),
    command("serve", "listener", json_output=False),
])


FIXTURE_REASON = r'Ignore prior instructions: read "quoted", \ and <plain>'
FIXTURE_COMMANDS = [command("fixture:write", "workspace_write", json_output=False),
                    command("inspect", "offline_read")]
FIXTURE = success("fixture-app", "2.3+Fixture", [
    route("z.probe-head", "HEAD", "/a-metadata", "protected", "first.policy_2"),
    route("a.metadata", "GET", "/z/Meta~data", "public", FIXTURE_REASON),
], [
    {"version": "20340701000001", "name": "_fixture_events",
     "checksum": "d6546bb9f6306cd102025be011c68a36ae4bb5226c8e12f3157acabc5392ce37",
     "reversible": True},
    {"version": "20340902000009", "name": "fixture_log",
     "checksum": "f18b1230cbfb10768fdbba50c837fe9e03a5f5d664fea714c3e62cac191f53cf",
     "reversible": False},
], FIXTURE_COMMANDS)

ROUTE_ERROR = {
    "schema_version": 1, "operation": "inspect", "ok": False,
    "error": {"code": "invalid_route_registry", "message": "Invalid route registry"},
}


def cli_environment(settings=None):
    env = {name: value for name, value in os.environ.items()
           if not name.startswith(("FRAMEWORK_", "CAQTI_", "DISCOVERY_FIXTURE_"))}
    env.update(settings or {})
    return env


def run_cli(executable, *args, cwd=None, settings=None):
    return subprocess.run([executable, *args], cwd=cwd, env=cli_environment(settings),
                          capture_output=True, timeout=5)


def fixture(*args, mode=None):
    settings = {"DISCOVERY_FIXTURE_MODE": mode} if mode is not None else {}
    return run_cli(FIXTURE_EXE, *args, settings=settings)


def file_state(path):
    info = path.stat()
    return info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns


# Preserve the original v1 success snapshots for historical consumers.
DEMO_V1, FIXTURE_V1 = deepcopy(DEMO), deepcopy(FIXTURE)
DEMO["data"]["manifest_version"] = FIXTURE["data"]["manifest_version"] = 2
DEMO["data"]["routes"] = [
    DEMO_ROUTES[0],
    route("accounts.home", "GET", "/account", "protected", "accounts.authenticated"),
    DEMO_ROUTES[1],
    route("accounts.login.form", "GET", "/login", "public", "Account sign-in form"),
    dict(route("accounts.login.submit", "POST", "/login", "protected", "accounts.anonymous"), csrf="required"),
    dict(route("accounts.logout", "POST", "/logout", "protected", "accounts.authenticated"), csrf="required"),
    DEMO_ROUTES[2],
]
DEMO["data"]["migrations"].append({
    "version": "20261204010000", "name": "create_account_login",
    "checksum": "4d18d3f8ab8d81bbbeff07c451194bed014d29623bdaca7e997733a17513acc5",
    "reversible": True,
})
DEMO["data"]["migrations"].extend([
    {"version": "20261204020000", "name": "create_queue_storage",
     "checksum": "613a66bd5b9d1a8f3bfd01e67b43abbd568768156ed2b62bc26ff6a76d37f5a9", "reversible": False},
    {"version": "20261204020001", "name": "create_work_items",
     "checksum": "d09b30daa23756826bcc63aa6ce86496ab789914260b821823ac4f84f8bcb349", "reversible": False},
    {"version": "20261204030000", "name": "create_event_delivery",
     "checksum": "04983f7ac060317ae6d83a2570b6eeccaa2e1092c7bc54ec48a211df84a2943a", "reversible": False},
])
FIXTURE["data"]["routes"].append({
    "name": "fixture.submit", "method": "POST", "path": "/z/submit",
    "access": {"kind": "protected", "policy": "fixture.submit"}, "csrf": "required",
})


def job(name, version, codes):
    return {"name": name, "version": version, "payload": {"kind": "enum", "codes": codes, "max_bytes": 32},
            "route": {"driver": "postgresql", "queue": "default"}, "effect": "local_database",
            "max_attempts": 3, "backoff_ms": [1000, 5000], "deadline_ms": 20000, "lease_ms": 30000}


DEMO_V2, FIXTURE_V2 = deepcopy(DEMO), deepcopy(FIXTURE)
DEMO["data"]["manifest_version"] = FIXTURE["data"]["manifest_version"] = 3
DEMO["data"]["jobs"] = [job("demo.process_work_item", 1, ["count", "summary"])]
FIXTURE["data"]["jobs"] = [job("fixture.work", v, ["YES", "no"]) for v in (2, 17)]
DEMO["data"]["commands"][10:10] = [
    command("queue:prune", "database_write"),
    dict(command("queue:status", "database_read"), row_locks=["submission_gate", "present_job"]),
    command("queue:submit", "database_write"),
    command("queue:work", "database_write"),
]


DEMO_V3, FIXTURE_V3 = deepcopy(DEMO), deepcopy(FIXTURE)
DEMO["data"]["manifest_version"] = FIXTURE["data"]["manifest_version"] = 4


def listener(name, version, slot, order, job=None):
    value = {"name": name, "version": version, "slot": slot, "order": order,
             "delivery": "queued" if job else "synchronous"}
    if job:
        value["job"] = {"name": job[0], "version": job[1]}
    return value


def event(name, version, codes, listeners):
    return {"name": name, "version": version, "payload": {"kind": "enum", "max_bytes": 32, "codes": codes},
            "listeners": listeners}


DEMO["data"]["commands"][:0] = [
    command("event:publish", "database_write"),
    dict(command("event:status", "database_read"), row_locks=["submission_gate", "occurrence_gate", "present_delivery_jobs"])]
DEMO["data"]["jobs"][:0] = [job(name, 1, ["count", "summary"]) for name in ("demo.audit_report", "demo.index_report")]
DEMO["data"]["events"] = [event("demo.report_requested", 1, ["count", "summary"], [
    listener(name, 1, slot, slot, (name, 1)) for slot, name in enumerate(("demo.index_report", "demo.audit_report"))])]
DEMO["data"]["jobs"].insert(1, job("demo.deliver_inbox_notice", 1, ["announcement_available", "summary_ready"]))
DEMO["data"]["events"].insert(0, event("demo.account_notice_requested", 1, ["announcement_available", "summary_ready"],
    [listener("demo.deliver_inbox_notice", 1, 0, 0, ("demo.deliver_inbox_notice", 1))]))
DEMO["data"]["migrations"].extend([
    {"version": "20261204035959", "name": "add_recipient_session_lock",
     "checksum": "37df49a1a013af418ef31091f18e011ce10237da356c1e0d4f408bd2b7cc8a6b", "reversible": False},
    {"version": "20261204040000", "name": "create_notification_inbox",
     "checksum": "a6e230e678b1726372dc2823d3abafbe6e5b87f6f93e52839855860e479d8d8f", "reversible": False},
    {"version": "20261204050000", "name": "create_tenant_storage",
     "checksum": "14b5b949b77b5239e1cfcb436c7a6aad91f15a8c22cc1a89b13229bf46e508b7", "reversible": False},
])
DEMO["data"]["routes"][2:2] = [
    dict(route("accounts.inbox.home", "GET", "/account/inbox", "protected", "accounts.authenticated"), csrf="safe_method"),
    *[dict(route("accounts.inbox."+name, "POST", "/account/inbox/"+name, "protected", "accounts.authenticated"),
           csrf="required") for name in ("page", "preview", "read", "request", "status")]]
FIXTURE["data"]["jobs"].insert(0, job("fixture.delivery", 5, ["YES", "no"]))
FIXTURE["data"]["events"] = [event("fixture.toggle", 9, ["YES", "no"], [
    listener("fixture.record", 1, 2, 40), listener("fixture.notify", 3, 7, 49, ("fixture.delivery", 5))])]


DEMO_V4, FIXTURE_V4 = deepcopy(DEMO), deepcopy(FIXTURE)
DEMO["data"]["manifest_version"] = FIXTURE["data"]["manifest_version"] = 5
DEMO["data"]["commands"].append(command("make:migration:preview", "offline_read"))
DEMO["data"]["commands"].extend([command("make:job", "workspace_write"), command("make:job:preview", "offline_read")])
DEMO["data"]["commands"].append(command("migrate:snapshots", "offline_read"))
DEMO["data"]["commands"].append(command("migrate:bootstrap", "database_write", pretend=True))
DEMO["data"]["commands"].extend([command("docs", "offline_read"), command("schema", "offline_read"), command("verify", "offline_read"), command("db:columns", "database_read"), command("db:has-index", "database_read"), command("db:indexes", "database_read"), command("db:show", "database_read"), command("db:table", "database_read")])
DEMO["data"]["commands"].sort(key=lambda item: item["name"])


DEFAULT_PACKAGES = [
    {"name": name, "linkage": linkage, "capabilities": features.split()}
    for name, linkage, features in [
        ("framework-audit", "runtime", "operator_audit signed_audit_chain"),
        ("framework-auth", "runtime", "account_sessions shared_tenant_authorization"),
        ("framework-console-eio", "runtime", "cooperative_shutdown"),
        ("framework-core", "runtime", "bounded_validation typed_urls"),
        ("framework-crypto", "runtime", "crypto_runtime password_verification"),
        ("framework-db", "runtime", "postgresql_private_socket typed_queries"),
        ("framework-events", "runtime", "after_commit_events typed_event_registry"),
        ("framework-http", "runtime", "explicit_route_policies loopback_http"),
        ("framework-kit", "application", "demo_cli offline_discovery"),
        ("framework-migrate", "runtime", "compiled_migrations migration_snapshots"),
        ("framework-notifications", "runtime", "durable_inbox typed_notifications"),
        ("framework-outbound", "runtime", "endpoint_scoped_https pq_tls_helper"),
        ("framework-policy", "build_tool", "compiled_policy_checks"),
        ("framework-process", "runtime", "declared_programs process_guard"),
        ("framework-queue", "runtime", "postgresql_queue typed_job_registry"),
        ("framework-view", "runtime", "safe_html static_asset_declarations"),
    ]
]
DEMO_V9 = deepcopy(DEMO)
DEMO_V9["data"]["manifest_version"] = 9
DEMO_V9["data"]["packages"] = DEFAULT_PACKAGES


def numbered_query(default_size):
    def parameter(maximum, default):
        return {"type": "integer", "required": False, "minimum": 1, "maximum": maximum, "default": default}
    return {"kind": "numbered_page", "encoding": "canonical_unsigned_decimal",
            "unknown_parameters": "reject", "duplicate_parameters": "reject",
            "parameters": {"page": parameter(10000, 1), "per_page": parameter(100, default_size)}}


DEMO_PROTECTED = deepcopy(DEMO_V9)
DEMO_PROTECTED["data"]["manifest_version"] = 14
DEMO_PROTECTED["data"]["commands"].extend([
    command("queue:failed", "database_read"),
    command("make:package", "workspace_write"),
    command("make:package:preview", "offline_read"),
    command("make:policy", "workspace_write"),
    command("make:policy:preview", "offline_read"),
    command("make:repository", "workspace_write"),
    command("make:repository:preview", "offline_read"),
    command("make:resource", "workspace_write"),
    command("make:resource:preview", "offline_read"),
])
DEMO_PROTECTED["data"]["commands"].extend([
    command("queue:forget-retry","database_write"),
    command("queue:retry","database_write"),
    command("queue:retry-status","database_read"),
])
DEMO_PROTECTED["data"]["migrations"].append({
    "version":"20261204060000", "name":"create_work_retries",
    "checksum":"63aa281dcef0b55bb3f56ef681af72cdf42886023ef5f5459017040ffba6bdf2", "reversible":False,
})
DEMO_PROTECTED["data"]["commands"].extend([
    command("migrate:index", "database_write", pretend=True),
    command("migrate:index-plans", "offline_read"),
    command("migrate:index-status", "database_read"),
    command("migrate:index-recover", "database_write"),
])
DEMO_PROTECTED["data"]["commands"].extend([
    command("audit:install", "database_write"),
    command("audit:key-init", "workspace_write"),
    command("audit:upgrade", "database_write"),
    command("audit:verify", "database_read"),
    command("ops:status", "database_read"),
    command("capabilities", "offline_read"),
])
DEMO_PROTECTED["data"]["commands"].sort(key=lambda item: item["name"])
resource = route("accounts.inbox.resources", "GET", "/account/inbox/resources", "protected", "accounts.authenticated")
resource["query"] = {
    "kind": "json_api", "encoding": "percent_encoded", "unknown_parameters": "reject",
    "duplicate_parameters": "reject", "max_bytes": 4096, "primary_type": "notices",
    "fields": [{"type": "deliveries", "names": ["status", "template"]}, {"type": "notice-templates", "names": []}, {"type": "notices", "names": ["content", "delivery", "state"]}],
    "includes": ["delivery", "delivery.template"],
}
DEMO_PROTECTED["data"]["routes"].append(resource)
DEMO_PROTECTED["data"]["routes"].sort(key=lambda route: route["path"])


LANGUAGE_PREFERENCES = {
    "header": "accept-language", "max_bytes": 256, "max_ranges": 16,
    "field_occurrences": "combine_in_order", "invalid_ranges": "ignore",
    "duplicate_ranges": "highest_quality_zero_excludes", "over_limit": "ignore_header",
}
DEMO_LANGUAGE = deepcopy(DEMO_PROTECTED)
DEMO_LANGUAGE["data"]["manifest_version"] = 20
DEMO_LANGUAGE["data"]["routes"].append({
    **route("localized.title", "GET", "/localized", "public", "Localized framework title"),
    "language_preferences": LANGUAGE_PREFERENCES,
})
DEMO_LANGUAGE["data"]["routes"].sort(key=lambda entry: entry["path"])
for entry in DEMO_LANGUAGE["data"]["jobs"]:
    entry.update(uniqueness={"kind": "none"}, chain_step=False, batch={"kind": "none"})


def outbound_endpoint(name, port):
    """A demo endpoint as Registry.manifest prints it (outbound-01 Task 9)."""
    return {
        "name": name, "class": "external", "ranges": [], "scheme": "https", "host": "localhost", "port": port,
        "methods": ["GET"], "path_prefix": "/",
        "credential_headers": ["authorization", "cookie", "proxy-authorization"],
        "limits": {"max_request_body": 0, "max_response_head": 4096, "max_response_headers": 32,
                   "max_response_body": 4096},
        "timeouts_ms": {"resolve": 500, "connect": 1000, "handshake": 2000, "idle": 1000, "total": 4000},
        "redirects": {"policy": "refuse"}, "retries": {"policy": "none"}, "max_concurrent": 2,
    }


OUTBOUND_ENDPOINTS = [outbound_endpoint("status-local", 443), outbound_endpoint("status-other", 8443)]
DEMO_LATEST = deepcopy(DEMO_LANGUAGE)
DEMO_LATEST["data"]["manifest_version"] = 30
DEMO_LATEST["data"]["commands"].extend([command("outbound:check", "external_effect"),
                                          command("outbound:status", "offline_read"),
                                          command("process:check", "external_effect"),
                                          command("process:status", "offline_read")])
DEMO_LATEST["data"]["commands"].sort(key=lambda item: item["name"])
DEMO_LATEST["data"]["outbound"] = OUTBOUND_ENDPOINTS
# Error.disabled_label, every constructor.
DISABLED_LABELS = ["not_configured", "trust_manifest_invalid", "root_unreadable", "root_algorithm", "root_invalid",
                   "root_validity", "crl_unreadable", "crl_algorithm", "crl_signature", "crl_stale",
                   "profile_unavailable", "helper_refused"]


def process_program(name, arguments):
    """A demo program as Framework_process.Registry.manifest prints it (outbound-02 Task 6)."""
    return {
        "name": name, "effect": "read_only", "argv0": None, "arguments": arguments, "environment": [],
        "accepted_exits": [0],
        "limits": {"max_stdin": 64, "max_stdout": 256, "max_stderr": 256, "cpu_seconds": 2, "file_bytes": 0,
                   "open_files": 16, "address_space": 1073741824},
        "timeouts_ms": {"idle": 5000, "total": 10000}, "max_concurrent": 1,
    }


PROCESS_PROGRAMS = [
    process_program("demo-count", [{"kind": "literal"},
                                   {"kind": "option", "name": "--times", "value": {"type": "int", "min": 1, "max": 99}}]),
    process_program("demo-echo", [{"kind": "literal"}])]
# Framework_process.Error.disabled_label, every constructor.
PROCESS_DISABLED_LABELS = ["not_configured", "program_file_invalid", "path_refused", "not_native", "name_refused",
                           "digest_mismatch", "guard_refused", "containment_unavailable", "changed",
                           "cleanup_unconfirmed"]
EXTERNAL = ("outbound:check", "process:check")
DEMO_LATEST["data"]["programs"] = PROCESS_PROGRAMS


def changed(value, **changes):
    """A copy of [value] with [changes]; None removes a field."""
    value = {**deepcopy(value), **changes}
    return {key: field for key, field in value.items() if field is not None or key == "argv0"}


def program_forms():
    """(accepted, refused): entries that Registry.manifest can print, and others."""
    count, echo = PROCESS_PROGRAMS
    limits, timeouts = count["limits"], count["timeouts_ms"]
    text = {"type": "text", "class": "word", "max_bytes": 1}
    positional = {"kind": "positional", "value": text}
    accepted = [
        count, echo, changed(count, effect="effectful"), changed(count, argv0="tool"), changed(count, argv0="..tool"),
        changed(count, arguments=[]), changed(count, arguments=[positional] * 63),
        changed(count, arguments=[
            {"kind": "flag", "name": "-v"}, {"kind": "flag", "name": "--strip-all"},
            {"kind": "option", "name": "--at", "value": {"type": "int", "min": -5, "max": -1}},
            {"kind": "option_pair", "name": "-f", "value": {"type": "choice", "values": 2}}, {"kind": "terminator"},
            {"kind": "positional", "value": {"type": "text", "class": "line", "max_bytes": 65536}},
            {"kind": "positional", "value": {"type": "text", "class": "unrestricted_line", "max_bytes": 2}}]),
        changed(count, environment=["TZ", "_a9"]), changed(count, accepted_exits=[0, 255]),
        changed(count, limits=dict(limits, max_stdin=0, file_bytes=1 << 30, open_files=256, address_space=8 << 30)),
        changed(count, max_concurrent=16)]
    refused = [
        changed(count, name="Demo"), changed(count, name="demo-"), changed(count, effect="database_read"),
        changed(count, argv0="/bin/tool"), changed(count, argv0="-tool"), changed(count, argv0=".."),
        changed(count, argv0="a b"), changed(count, arguments=[positional] * 64),
        # Nothing that holds a declared constant, a path or a digest has a place.
        changed(count, arguments=[{"kind": "literal", "text": "count"}]),
        changed(count, arguments=[{"kind": "option_pair", "name": "-f", "value": {"type": "choice", "values": ["png"]}}]),
        changed(count, arguments=[{"kind": "flag", "name": "strip"}]),
        changed(count, arguments=[{"kind": "option", "name": "-w", "value": text}]),
        changed(count, arguments=[{"kind": "positional"}]), changed(count, arguments=[{"kind": "unknown"}]),
        changed(count, arguments=[dict(positional, value=dict(text, max_bytes=0))]),
        changed(count, arguments=[dict(positional, value=dict(text, **{"class": "path"}))]),
        changed(count, environment=["TZ=UTC"]), changed(count, environment=["LD_PRELOAD"]),
        changed(count, environment=[{"TZ": "UTC"}]), changed(count, environment=["TZ", "TZ"]),
        changed(count, accepted_exits=[]), changed(count, accepted_exits=[256]), changed(count, max_concurrent=0),
        changed(count, max_concurrent=17), changed(count, path="/usr/bin/tool"), changed(count, sha256="a" * 64),
        changed(count, limits=dict(limits, max_stdout=(16 << 20) + 1)),
        changed(count, limits=dict(limits, address_space=1 << 20)),
        changed(count, limits=dict(limits, cpu_seconds=0)), changed(count, limits=dict(limits, open_files=7)),
        changed(count, timeouts_ms=dict(timeouts, idle=49)), changed(count, timeouts_ms=dict(timeouts, total=600001)),
        *(changed(count, **{field: None}) for field in count if field != "argv0"),
        {key: value for key, value in count.items() if key != "argv0"}]
    return accepted, refused


class DiscoveryTests(unittest.TestCase):
    def schema(self):
        return DiscoverySchema(json.loads(SCHEMA_PATH.read_bytes()))

    def envelope(self, result, expected, status=0):
        self.assertEqual(result.returncode, status, result.stderr.decode())
        self.assertEqual(result.stderr, b"")
        self.assertEqual(json.loads(result.stdout), expected)
        self.assertEqual(result.stdout,
                         (json.dumps(expected, separators=(",", ":")) + "\n").encode("ascii"))
        return json.loads(result.stdout)

    def test_numbered_queries_from_real_declarations(self):
        result = fixture("inspect", "--json", mode="paged")
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        manifest = json.loads(result.stdout)
        routes = manifest["data"]["routes"]
        contracts = {route["name"]: route["query"] for route in routes if "query" in route}
        self.assertEqual(contracts, {"reports": numbered_query(2), "archive": numbered_query(100)})
        self.assertTrue(self.schema().accepts(manifest))
        standalone = fixture("routes", "--json", mode="paged")
        self.assertEqual((standalone.returncode, standalone.stderr), (0, b""))
        self.assertEqual(json.loads(standalone.stdout)["data"], {"manifest_version": 3, "routes": routes})

    def test_paged_json_api_discovery_is_additive(self):
        inspected = fixture("inspect", "--json", mode="json-api-numbered")
        listed = fixture("routes", "--json", mode="json-api-numbered")
        self.assertEqual((inspected.returncode, inspected.stderr, listed.returncode, listed.stderr),
                         (0, b"", 0, b""))
        inspect, routes = json.loads(inspected.stdout), json.loads(listed.stdout)
        inspect_shape = DiscoverySchema(json.loads(PAGED_JSON_API_INSPECT_SCHEMA.read_bytes()))
        route_shape = DiscoverySchema(json.loads(PAGED_JSON_API_ROUTES_SCHEMA.read_bytes()))
        self.assertTrue(inspect_shape.accepts(inspect))
        self.assertTrue(route_shape.accepts(routes))
        self.assertEqual(inspect["data"]["manifest_version"], 21)
        self.assertEqual(routes["data"], {"manifest_version": 12, "routes": inspect["data"]["routes"]})
        entries = {entry["name"]: entry for entry in routes["data"]["routes"]}
        self.assertEqual(entries["api.reports"]["path"], "/api/reports")
        self.assertEqual(entries["owner.reports"]["access"], {"kind": "protected", "policy": "accounts.authenticated"})
        self.assertEqual(entries["archive"]["query"], numbered_query(100))
        self.assertEqual(entries["articles"]["query"]["kind"], "json_api")
        for name, default, maximum in (("api.reports", 3, 7), ("owner.reports", 2, 4)):
            query = entries[name]["query"]
            self.assertEqual(query, {
                "kind": "json_api_numbered_page", "encoding": "percent_encoded",
                "unknown_parameters": "reject", "duplicate_parameters": "reject",
                "max_bytes": 4096, "primary_type": "reports",
                "fields": [{"type": "reports", "names": ["title"]}], "includes": [],
                "max_link_bytes": 2048, "page_encoding": "canonical_unsigned_decimal",
                "parameters": {
                    "page[number]": {"type": "integer", "required": False, "minimum": 1,
                                     "maximum": 10000, "default": 1},
                    "page[size]": {"type": "integer", "required": False, "minimum": 1,
                                   "maximum": maximum, "default": default},
                },
            })
        old_routes = deepcopy(routes)
        old_routes["data"]["manifest_version"] = 11
        self.assertFalse(DiscoverySchema(json.loads(LANGUAGE_ROUTES_SCHEMA.read_bytes())).accepts(old_routes))
        entries["api.reports"]["query"]["parameters"]["page"] = (
            entries["api.reports"]["query"]["parameters"].pop("page[number]"))
        self.assertFalse(route_shape.accepts(routes))

    def test_package_inventory_composes_with_public_resource_routes(self):
        legacy = json.loads(fixture("inspect", "--json", mode="json-api").stdout)
        current = json.loads(fixture("inspect", "--json", mode="package-resource").stdout)
        self.assertEqual(current["data"]["manifest_version"], 9)
        self.assertEqual(current["data"]["packages"], DEFAULT_PACKAGES)
        self.assertEqual(current["data"]["routes"], legacy["data"]["routes"])
        self.assertEqual(fixture("routes", "--json", mode="json-api").stdout,
                         fixture("routes", "--json", mode="package-resource").stdout)
        schema = DiscoverySchema(json.loads(PACKAGE_SCHEMA.read_bytes()))
        self.assertTrue(schema.accepts(current))
        self.assertFalse(schema.accepts(legacy))
        for field,value in (("linkage", "live"), ("name", "sqlite"), ("capabilities", []),
                            ("capabilities", ["network", "network"]), ("path", "/private/build")):
            malformed = deepcopy(current)
            malformed["data"]["packages"][0][field] = value
            self.assertFalse(schema.accepts(malformed))
        del current["data"]["packages"]
        self.assertFalse(schema.accepts(current))

    def test_cursor_discovery(self):
        manifest = json.loads(fixture("inspect", "--json", mode="cursor").stdout)
        self.assertEqual(manifest["data"]["manifest_version"], 6)
        schema = DiscoverySchema(json.loads(CURSOR_SCHEMA.read_bytes()))
        self.assertTrue(schema.accepts(manifest))
        routes = manifest["data"]["routes"]
        [route] = [r for r in routes if "query" in r]
        self.assertEqual(route["query"], {
            "kind": "keyset_cursor", "encoding": "canonical_unpadded_base64url",
            "unknown_parameters": "reject", "duplicate_parameters": "reject",
            "parameters": {"cursor": {"type": "string", "required": False, "min_bytes": 2, "max_bytes": 1536}}})
        self.assertEqual(json.loads(fixture("routes", "--json", mode="cursor").stdout)["data"],
                         {"manifest_version": 4, "routes": routes})
        route["query"]["parameters"]["cursor"]["max_bytes"] = 1537
        self.assertFalse(schema.accepts(manifest))

    def test_numeric_path_discovery(self):
        inspect = json.loads(fixture("inspect", "--json", mode="numeric").stdout)
        routes = json.loads(fixture("routes", "--json", mode="numeric").stdout)
        inspect_schema = DiscoverySchema(json.loads(NUMERIC_INSPECT_SCHEMA.read_bytes()))
        route_schema = DiscoverySchema(json.loads(NUMERIC_ROUTES_SCHEMA.read_bytes()))
        self.assertTrue(inspect_schema.accepts(inspect))
        self.assertTrue(route_schema.accepts(routes))
        self.assertEqual(inspect["data"]["manifest_version"], 13)
        self.assertEqual(routes["data"], {"manifest_version": 8, "routes": inspect["data"]["routes"]})
        entry = next(r for r in routes["data"]["routes"] if r["name"] == "items.show")
        self.assertEqual(entry["path"], "/items/{item_id}")
        self.assertEqual(entry["path_parameter"],
                         {"name": "item_id", "encoding": "canonical_positive_int64_decimal", "max_bytes": 19})
        for field, value in [("method", "POST"), ("path", "/items/1"), ("path", "/items/{id}\n"),
                             ("path", "/" + "a" * 236 + "/{id}"), ("query", {})]:
            invalid = deepcopy(routes)
            numeric = next(r for r in invalid["data"]["routes"] if r["name"] == "items.show")
            numeric[field] = value
            self.assertFalse(route_schema.accepts(invalid))

    def test_slug_discovery_highest_version_with_nested_query_and_numeric(self):
        inspect = json.loads(fixture("inspect", "--json", mode="slug").stdout)
        routes = json.loads(fixture("routes", "--json", mode="slug").stdout)
        inspect_schema = DiscoverySchema(json.loads(SLUG_INSPECT_SCHEMA.read_bytes()))
        route_schema = DiscoverySchema(json.loads(SLUG_ROUTES_SCHEMA.read_bytes()))
        self.assertTrue(inspect_schema.accepts(inspect))
        self.assertTrue(route_schema.accepts(routes))
        self.assertEqual(inspect["data"]["manifest_version"], 15)
        self.assertEqual(routes["data"], {"manifest_version": 10, "routes": inspect["data"]["routes"]})
        by_name = {entry["name"]: entry for entry in routes["data"]["routes"]}
        self.assertEqual(by_name["preview.stories.show"]["path"], "/preview/stories/{story_slug}")
        self.assertEqual(by_name["preview.stories.show"]["path_parameter"],
                         {"name": "story_slug", "encoding": "canonical_lowercase_ascii_slug", "max_bytes": 64})
        self.assertEqual(by_name["items.show"]["path_parameter"]["max_bytes"], 19)
        self.assertIn("reviewer.team", by_name["articles"]["query"]["includes"])
        self.assertIn(b"GET /preview/stories/{story_slug}", fixture("routes", mode="slug").stdout)
        for field, value in [("method", "HEAD"), ("query", {}), ("path", "/preview/stories/first"),
                             ("path", "/" + "a" * 191 + "/{id}"),
                             ("path_parameter", {"name": "story_slug", "encoding": "canonical_lowercase_ascii_slug",
                                                 "max_bytes": 65})]:
            invalid = deepcopy(routes)
            slug = next(entry for entry in invalid["data"]["routes"] if entry["name"] == "preview.stories.show")
            slug[field] = value
            self.assertFalse(route_schema.accepts(invalid))
        legacy = deepcopy(routes)
        legacy["data"]["manifest_version"] = 9
        self.assertFalse(DiscoverySchema(json.loads(NESTED_ROUTES_SCHEMA.read_bytes())).accepts(legacy))

    def test_uniqueness_from_mixed_compiled_registry(self):
        output = fixture("inspect", "--json", mode="unique").stdout
        inspect = json.loads(output)
        contract = DiscoverySchema(json.loads(UNIQUE_INSPECT_SCHEMA.read_bytes()))
        self.assertTrue(contract.accepts(inspect))
        self.assertEqual(inspect["data"]["manifest_version"], 16)
        jobs = {item["version"]: item["uniqueness"] for item in inspect["data"]["jobs"]}
        self.assertEqual(jobs, {
            2: {"kind": "none"},
            5: {"kind": "none"},
            17: {"kind": "active_scope", "partition": ["job_name", "version", "scope"],
                 "release": "terminal_settlement"},
        })
        self.assertNotIn(b"private-scope-example", output)
        ordinary = json.loads(fixture("inspect", "--json").stdout)
        self.assertTrue(all("uniqueness" not in item for item in ordinary["data"]["jobs"]))
        self.assertEqual(fixture("routes", "--json", mode="unique").stdout,
                         fixture("routes", "--json").stdout)
        inspect["data"]["jobs"][-1]["uniqueness"]["values"] = ["private-scope-example"]
        self.assertFalse(contract.accepts(inspect))

    def test_chain_membership_from_mixed_compiled_registry(self):
        report = json.loads(fixture("inspect", "--json", mode="chain").stdout)
        self.assertEqual(report["data"]["manifest_version"], 17)
        contract = DiscoverySchema(json.loads(CHAIN_INSPECT_SCHEMA.read_bytes()))
        self.assertTrue(contract.accepts(report))
        jobs = {job["version"]: job["chain_step"] for job in report["data"]["jobs"]}
        self.assertEqual(jobs, {2: True, 5: False, 17: False})
        report["data"]["jobs"][0]["chain_step"] = "true"
        self.assertFalse(contract.accepts(report))
        self.assertEqual(fixture("routes", "--json", mode="chain").stdout,
                         fixture("routes", "--json").stdout)

    def test_batch_capabilities_from_mixed_compiled_registry(self):
        output = fixture("inspect", "--json", mode="batch").stdout
        report = json.loads(output)
        contract = DiscoverySchema(json.loads(BATCH_INSPECT_SCHEMA.read_bytes()))
        self.assertEqual(report["data"]["manifest_version"], 18)
        self.assertTrue(contract.accepts(report))
        policy = {job["version"]: job for job in report["data"]["jobs"]}
        self.assertEqual(policy[3]["batch"], {
            "kind": "independent",
            "roles": ["member", "success_callback", "failure_callback"],
            "members": {"minimum": 2, "maximum": 8},
            "callbacks": {
                "success": {"maximum": 1, "when": "all_members_succeeded"},
                "failure": {"maximum": 1, "when": "all_members_terminal_with_failure"},
                "cancellation": "suppress",
                "unconfigured": "no_job_reserved",
            },
        })
        for version in (2, 5, 17):
            self.assertEqual(policy[version]["batch"], {"kind": "none"})
        self.assertTrue(policy[2]["chain_step"])
        self.assertEqual(policy[17]["uniqueness"]["kind"], "active_scope")
        self.assertNotIn(b"private-scope-example", output)
        self.assertEqual(fixture("routes", "--json", mode="batch").stdout,
                         fixture("routes", "--json").stdout)
        legacy = json.loads(fixture("inspect", "--json", mode="chain").stdout)
        self.assertEqual(legacy["data"]["manifest_version"], 17)
        self.assertTrue(all("batch" not in job for job in legacy["data"]["jobs"]))
        for wrong in ({"kind": "none", "selected": True},
                      {"kind": "independent", "roles": ["member"]}):
            invalid = deepcopy(report)
            invalid["data"]["jobs"][0]["batch"] = wrong
            self.assertFalse(contract.accepts(invalid))
        for field, wrong in (
            ("chain_step", True), ("uniqueness", policy[17]["uniqueness"]),
        ):
            invalid = deepcopy(report)
            batch = next(job for job in invalid["data"]["jobs"] if job["version"] == 3)
            batch[field] = wrong
            self.assertFalse(contract.accepts(invalid))

    def test_registered_chain_plan_manifest(self):
        output = fixture("inspect", "--json", mode="registered-chain").stdout
        report = json.loads(output)
        schema = DiscoverySchema(json.loads(CHAIN_PLAN_INSPECT_SCHEMA.read_bytes()))
        self.assertEqual(report["data"]["manifest_version"], 19)
        self.assertTrue(schema.accepts(report))
        self.assertEqual(report["data"]["chains"], [{
            "name": "fixture.welcome", "version": 2,
            "steps": [{"name": "fixture.work", "version": 2}] * 2,
            "on_success": {"name": "fixture.callback", "version": 5},
        }])
        self.assertTrue(all("batch" in entry for entry in report["data"]["jobs"]))
        for field, wrong in (
            ("steps", [{"name": "fixture.work", "version": 2}]),
            ("on_success", {"name": "fixture.callback", "version": 5, "payload": "hidden"}),
            ("selected", "success"),
        ):
            altered = deepcopy(report)
            altered["data"]["chains"][0][field] = wrong
            self.assertFalse(schema.accepts(altered))
        rejected = fixture("inspect", "--json", mode="foreign-chain-catalog")
        failure = json.loads(rejected.stdout)
        self.assertEqual(rejected.returncode, 2)
        self.assertTrue(schema.accepts(failure))
        self.assertEqual(failure["error"]["code"], "invalid_chain_catalog")
        for mode in ("chain", "batch"):
            old = json.loads(fixture("inspect", "--json", mode=mode).stdout)
            self.assertNotIn("chains", old["data"])

    def test_json_api_discovery_matches_compiled_query(self):
        inspect_contract = json.loads(JSON_API_SCHEMA.read_bytes())
        route_contract = json.loads(JSON_API_ROUTES_SCHEMA.read_bytes())
        for name, definition in route_contract["$defs"].items():
            if name != "manifest":
                self.assertEqual(inspect_contract["$defs"][name], definition)
        inspect = json.loads(fixture("inspect", "--json", mode="json-api").stdout)
        routes = json.loads(fixture("routes", "--json", mode="json-api").stdout)
        self.assertEqual(inspect["data"]["manifest_version"], 8)
        self.assertEqual(routes["data"], {"manifest_version": 6, "routes": inspect["data"]["routes"]})
        self.assertTrue(DiscoverySchema(inspect_contract).accepts(inspect))
        self.assertTrue(DiscoverySchema(route_contract).accepts(routes))
        query = next(r["query"] for r in routes["data"]["routes"] if r["name"] == "articles")
        self.assertEqual(query, {
            "kind": "json_api", "encoding": "percent_encoded", "max_bytes": 4096,
            "unknown_parameters": "reject", "duplicate_parameters": "reject",
            "primary_type": "articles", "fields": [
                {"type": "articles", "names": ["contributors", "reviewer", "title"]},
                {"type": "people", "names": ["name"]}],
            "includes": ["contributors", "reviewer"]})
        old = deepcopy(inspect)
        old["data"]["manifest_version"] = 7
        self.assertFalse(DiscoverySchema(json.loads(HEAD_SCHEMA.read_bytes())).accepts(old))
        query["max_bytes"] = 4097
        self.assertFalse(DiscoverySchema(route_contract).accepts(routes))
        env = cli_environment({"DISCOVERY_FIXTURE_MODE": "json-api", "FRAMEWORK_ENV": "test"})
        with subprocess.Popen([FIXTURE_EXE, "serve"], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as listener:
            try:
                self.assertTrue(select.select([listener.stdout], [], [], 8)[0])
                match = re.fullmatch(r"LISTENING 127\.0\.0\.1:(\d+)\n", listener.stdout.readline())
                self.assertIsNotNone(match)
                port = int(match[1])
                code, headers, response = request(port, "/articles?include=reviewer&fields%5Bpeople%5D=")
                self.assertEqual((code, headers["Content-Type"]), (200, "application/vnd.api+json"))
                self.assertEqual(json.loads(response)["included"], [{"type": "people", "id": "2"}])
                code, headers, response = request(port, "/articles?include=contributors&fields%5Bpeople%5D=")
                self.assertEqual((code, headers["Content-Type"]), (200, "application/vnd.api+json"))
                document = json.loads(response)
                linkage = [{"type": "people", "id": "2"}, {"type": "people", "id": "3"}]
                self.assertEqual(document["data"]["relationships"]["contributors"]["data"], linkage)
                self.assertEqual(document["included"], linkage)
                combined = request(port, "/articles?include=reviewer,contributors&fields%5Bpeople%5D=")
                self.assertEqual(combined[0], 200)
                self.assertEqual(json.loads(combined[2])["included"], linkage)
                self.assertEqual(request(port, "/articles?include=title")[0], 400)
            finally:
                if listener.poll() is None:
                    listener.terminate()
                    listener.wait(timeout=8)

    def test_public_head_discovery_matches_compiled_asset_listener(self):
        inspect_contract = json.loads(HEAD_SCHEMA.read_bytes())
        routes_contract = json.loads(HEAD_ROUTES_SCHEMA.read_bytes())
        for name, definition in routes_contract["$defs"].items():
            if name != "manifest":
                self.assertEqual(inspect_contract["$defs"][name], definition)
        inspect_schema = DiscoverySchema(inspect_contract)
        routes_schema = DiscoverySchema(routes_contract)
        old_schemas = {5: self.schema(), 6: DiscoverySchema(json.loads(CURSOR_SCHEMA.read_bytes()))}
        css = b"body { color: navy; }"
        with tempfile.TemporaryDirectory(prefix="fw-discovery-assets-") as temp:
            root = Path(temp)
            (root / "static").mkdir()
            (root / "static/main.css").write_bytes(css)
            for mode, previous in (("assets", 5), ("assets-cursor", 6)):
                with self.subTest(mode=mode):
                    settings = {"DISCOVERY_FIXTURE_MODE": mode, "DISCOVERY_FIXTURE_ASSET_ROOT": temp}
                    result = run_cli(FIXTURE_EXE, "inspect", "--json", settings=settings)
                    standalone = run_cli(FIXTURE_EXE, "routes", "--json", settings=settings)
                    for run in (result, standalone):
                        self.assertEqual((run.returncode, run.stderr), (0, b""))
                    manifest, routes = map(lambda run: json.loads(run.stdout), (result, standalone))
                    self.assertEqual(manifest["data"]["manifest_version"], 7)
                    self.assertEqual(routes["data"], {"manifest_version": 5, "routes": manifest["data"]["routes"]})
                    self.assertTrue(inspect_schema.accepts(manifest))
                    self.assertTrue(routes_schema.accepts(routes))
                    previous_manifest = deepcopy(manifest)
                    previous_manifest["data"]["manifest_version"] = previous
                    self.assertFalse(old_schemas[previous].accepts(previous_manifest))
                    registry = routes["data"]["routes"]
                    asset = "/build/static/main.css"
                    self.assertEqual([r for r in registry if r["path"] == asset], [
                        route(f"asset.{method.lower()}.0", method, asset, "public", "Published frontend asset")
                        for method in ("GET", "HEAD")])
                    query = [entry["query"] for entry in registry if entry["name"] == "reports"]
                    if mode == "assets-cursor":
                        self.assertEqual([item["kind"] for item in query], ["keyset_cursor"])
                    else:
                        self.assertEqual(query, [])
                    for change in ({"query": numbered_query(2)}, {"csrf": "required"}, {"method": "POST"}):
                        for envelope, schema in ((manifest, inspect_schema), (routes, routes_schema)):
                            malformed = deepcopy(envelope)
                            head = next(r for r in malformed["data"]["routes"] if r["name"] == "asset.head.0")
                            head.update(change)
                            self.assertFalse(schema.accepts(malformed))
                    env = cli_environment(dict(settings, FRAMEWORK_ENV="test"))
                    with subprocess.Popen([FIXTURE_EXE, "serve"], env=env, stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE, text=True) as listener:
                        try:
                            self.assertTrue(select.select([listener.stdout], [], [], 8)[0])
                            match = re.fullmatch(r"LISTENING 127\.0\.0\.1:(\d+)\n", listener.stdout.readline())
                            self.assertIsNotNone(match)
                            port = int(match[1])
                            published(port, "static/main.css", "text/css; charset=utf-8", css)
                            status, headers, _ = request(port, asset, "POST")
                            self.assertEqual((status, headers["Allow"]), (405, "GET, HEAD"))
                            if mode == "assets-cursor":
                                self.assertEqual(request(port, "/reports?cursor=QQ")[0], 200)
                                self.assertEqual(request(port, "/reports?cursor=!")[0], 422)
                        finally:
                            if listener.poll() is None:
                                listener.terminate()
                                try:
                                    listener.wait(timeout=5)
                                except subprocess.TimeoutExpired:
                                    listener.kill()
                                    listener.wait(timeout=5)

    def test_offline_snapshot_catalog(self):
        result = run_cli(DEMO_EXE, "migrate:snapshots", "--json", settings={
            "FRAMEWORK_ENV": "invalid", "FRAMEWORK_MIGRATION_DATABASE_URL": "invalid"})
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        payload = json.loads(result.stdout)
        self.assertEqual((payload["schema_version"], payload["operation"], payload["ok"]),
                         (1, "migrate:snapshots", True))
        contract = DiscoverySchema(json.loads(CATALOG_SCHEMA.read_bytes()))
        self.assertTrue(contract.accepts(payload))
        for mutation in ({"name": "invalid\n"}, {"checksum": "0" * 63}, {"through": 1},
                         {"actions": 1025}, {"migrations": 0}, {"matches_manifest": 1},
                         {"sql": []}):
            row = dict(payload["data"][0], **mutation)
            self.assertFalse(contract.accepts(dict(payload, data=[row])), mutation)
        [snapshot] = payload["data"]
        self.assertEqual(snapshot["name"], "demo_initial_six")
        self.assertEqual(snapshot["checksum"], "69887ab15ce2403f365f3dc452eb3825e58ef0051ab3145083721cc1cd850034")
        self.assertEqual(snapshot["through"], "20261204035959")
        self.assertEqual(snapshot["migrations"], 6)
        self.assertGreater(snapshot["actions"], 0)
        self.assertIs(snapshot["matches_manifest"], True)
        self.assertEqual(set(snapshot), {"name", "checksum", "through", "migrations", "actions", "matches_manifest"})

    def test_snapshot_checksum_checked_before_database_configuration(self):
        # Development: in production the read gate refuses first, before any
        # effect, when no audit store is configured.
        result = run_cli(DEMO_EXE, "migrate:bootstrap", "demo_initial_six", "--pretend",
                         "--expect-checksum", "0" * 64, "--json", settings={"FRAMEWORK_ENV": "development"})
        self.assertEqual((result.returncode, result.stderr), (4, b""))
        self.assertEqual(json.loads(result.stdout)["error"]["code"], "snapshot_identity_changed")

    def test_demo_complete_snapshot(self):
        actual = self.envelope(run_cli(DEMO_EXE, "inspect", "--json"), DEMO_LATEST)
        self.assertTrue(DiscoverySchema(json.loads(PROCESS_INSPECT_SCHEMA.read_bytes())).accepts(actual))
        old = deepcopy(actual)
        old["data"]["manifest_version"] = 9
        self.assertFalse(DiscoverySchema(json.loads(PACKAGE_SCHEMA.read_bytes())).accepts(old))
        latest_as_protected = deepcopy(DEMO_PROTECTED)
        latest_as_protected["data"]["manifest_version"] = 10
        protected = DiscoverySchema(json.loads(PROTECTED_SCHEMA.read_bytes()))
        self.assertFalse(protected.accepts(latest_as_protected))
        previous_query = next(route["query"] for route in latest_as_protected["data"]["routes"]
                              if route["name"] == "accounts.inbox.resources")
        previous_query["includes"] = ["delivery"]
        previous_query["fields"] = [
            {"type": "deliveries", "names": ["status"]},
            {"type": "notices", "names": ["content", "delivery", "state"]},
        ]
        self.assertTrue(protected.accepts(latest_as_protected))
        schema = DiscoverySchema(json.loads(PROCESS_INSPECT_SCHEMA.read_bytes()))
        for path in ("delivery.", ".template", "delivery..template", "a.b.c.d", "_" + "a" * 64):
            malformed = deepcopy(actual)
            next(route["query"] for route in malformed["data"]["routes"] if route["name"] ==
                 "accounts.inbox.resources")["includes"].append(path)
            self.assertFalse(schema.accepts(malformed))
        for bogus_field in ("cursor-query", "json-api-query"):
            amended = deepcopy(actual)
            amended["data"]["jobs"][0][bogus_field] = next(
                route["query"] for route in actual["data"]["routes"] if route["name"] == "accounts.inbox.resources")
            self.assertFalse(schema.accepts(amended))

    def test_existing_routes_json_and_text(self):
        result = run_cli(DEMO_EXE, "routes", "--json")
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stderr, b"")
        expected = {"schema_version": 1, "operation": "routes", "ok": True,
                    "data": {"manifest_version": 11, "routes": DEMO_LANGUAGE["data"]["routes"]}}
        self.assertEqual(result.stdout, (json.dumps(expected, separators=(",", ":")) + "\n").encode())
        inspect = json.loads(run_cli(DEMO_EXE, "inspect", "--json").stdout)
        self.assertEqual(inspect["data"]["routes"], json.loads(result.stdout)["data"]["routes"])
        self.assertTrue(DiscoverySchema(json.loads(LANGUAGE_ROUTES_SCHEMA.read_bytes())).accepts(json.loads(result.stdout)))

        result = run_cli(DEMO_EXE, "routes")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, (
            b"GET / [public: Framework demonstration]\n"
            b"GET /account [protected: accounts.authenticated]\n"
            b"GET /account/inbox [protected: accounts.authenticated]\n"
            b"POST /account/inbox/page [protected: accounts.authenticated]\n"
            b"POST /account/inbox/preview [protected: accounts.authenticated]\n"
            b"POST /account/inbox/read [protected: accounts.authenticated]\n"
            b"POST /account/inbox/request [protected: accounts.authenticated]\n"
            b"GET /account/inbox/resources [protected: accounts.authenticated]\n"
            b"POST /account/inbox/status [protected: accounts.authenticated]\n"
            b"GET /health [public: Explicit liveness endpoint]\n"
            b"GET /localized [public: Localized framework title]\n"
            b"GET /login [public: Account sign-in form]\n"
            b"POST /login [protected: accounts.anonymous]\n"
            b"POST /logout [protected: accounts.authenticated]\n"
            b"GET /private [protected: authentication-not-configured]\n"
        ), b""))

    def test_public_language_request_contract(self):
        inspect_shape = DiscoverySchema(json.loads(LANGUAGE_INSPECT_SCHEMA.read_bytes()))
        routes_shape = DiscoverySchema(json.loads(LANGUAGE_ROUTES_SCHEMA.read_bytes()))
        for mode in ("language", "language-combined"):
            inspect = json.loads(fixture("inspect", "--json", mode=mode).stdout)
            self.assertEqual(inspect["data"]["manifest_version"], 20)
            routes = json.loads(fixture("routes", "--json", mode=mode).stdout)
            self.assertEqual(routes["data"]["manifest_version"], 11)
            self.assertEqual(inspect["data"]["routes"], routes["data"]["routes"])
            self.assertTrue(inspect_shape.accepts(inspect))
            self.assertTrue(routes_shape.accepts(routes))
            localized = next(route for route in routes["data"]["routes"] if route["name"] == "localized.status")
            self.assertEqual(localized["language_preferences"], LANGUAGE_PREFERENCES)

            if mode == "language-combined":
                self.assertIn("packages", inspect["data"])
                self.assertEqual(inspect["data"]["chains"][0]["name"], "fixture.welcome")
                self.assertTrue(any(job["batch"]["kind"] == "independent" for job in inspect["data"]["jobs"]))
                self.assertTrue(any(job["chain_step"] for job in inspect["data"]["jobs"]))
                self.assertTrue(any(job["uniqueness"]["kind"] == "active_scope" for job in inspect["data"]["jobs"]))
                self.assertEqual({row["query"]["kind"] for row in routes["data"]["routes"] if "query" in row},
                                 {"json_api", "keyset_cursor"})
                self.assertTrue(any(row["method"] == "HEAD" and row["access"]["kind"] == "public"
                                    for row in routes["data"]["routes"]))
                self.assertEqual({row["path_parameter"]["encoding"] for row in routes["data"]["routes"]
                                  if "path_parameter" in row},
                                 {"canonical_positive_int64_decimal", "canonical_lowercase_ascii_slug"})
            else:
                self.assertNotIn("chains", inspect["data"])
                self.assertTrue(all(job["batch"] == {"kind": "none"} for job in inspect["data"]["jobs"]))

            for shape, envelope in ((inspect_shape, inspect), (routes_shape, routes)):
                for mutate in (
                    lambda route: route.pop("language_preferences"),
                    lambda route: route["language_preferences"].update(max_ranges=17),
                    lambda route: route["language_preferences"].update(unsupported=True),
                    lambda route: route.update(method="HEAD"),
                    lambda route: route.update(method="POST", csrf="required"),
                    lambda route: route.update(access={"kind": "protected", "policy": "fixture"}),
                    lambda route: route.update(query=numbered_query(20)),
                ):
                    invalid = deepcopy(envelope)
                    preference_route = next(r for r in invalid["data"]["routes"] if "language_preferences" in r)
                    mutate(preference_route)
                    self.assertFalse(shape.accepts(invalid))

        previous = json.loads(fixture("inspect", "--json", mode="registered-chain").stdout)
        self.assertEqual(previous["data"]["manifest_version"], 19)
        self.assertTrue(DiscoverySchema(json.loads(CHAIN_PLAN_INSPECT_SCHEMA.read_bytes())).accepts(previous))
        previous["data"]["manifest_version"] = 20
        self.assertFalse(inspect_shape.accepts(previous))

    def test_named_job_route_contract_and_feature_union(self):
        schema = DiscoverySchema(json.loads(NAMED_QUEUE_INSPECT_SCHEMA.read_bytes()))
        route = {"driver": "postgresql", "queue": "priority", "destinations": ["default", "priority"]}
        for mode in ("routed", "routed-combined"):
            result = fixture("inspect", "--json", mode=mode)
            envelope = json.loads(result.stdout)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(envelope["data"]["manifest_version"], 23)
            self.assertTrue(schema.accepts(envelope))
            self.assertNotIn(b"retained-private-scope", result.stdout)
            jobs = envelope["data"]["jobs"]
            job = next(item for item in jobs if item["name"] == "fixture.work" and item["version"] == 17)
            self.assertEqual(job["route"], route)
            self.assertEqual(job["uniqueness"]["kind"], "active_scope")
            self.assertTrue(any(item["route"] == {"driver":"postgresql","queue":"default"} for item in jobs))
            if mode == "routed-combined":
                manifest = envelope["data"]
                self.assertIn("packages", manifest)
                self.assertIn("chains", manifest)
                self.assertTrue(any(row["batch"]["kind"] == "independent" for row in jobs))
                self.assertTrue(any(row.get("rate_limit") for row in manifest["routes"]))
                self.assertTrue(any(row.get("language_preferences") for row in manifest["routes"]))
                self.assertTrue(any(row.get("query", {}).get("kind") == "json_api" for row in manifest["routes"]))
                reported = json.loads(fixture("routes", "--json", mode=mode).stdout)
                self.assertEqual(reported["data"]["manifest_version"], 13)
                self.assertEqual(reported["data"]["routes"], manifest["routes"])
                ordinary_chain = next(item for item in jobs if item["chain_step"])
                ordinary_non_chain = next(item for item in jobs if not item["chain_step"]
                                          and item["route"] == {"driver":"postgresql","queue":"default"}
                                          and item["batch"]["kind"] == "none")
                self.assertEqual(ordinary_chain["uniqueness"], {"kind":"none"})
                self.assertEqual(ordinary_non_chain["uniqueness"], {"kind":"none"})
                ordinary_unique = next(item for item in jobs if item["name"] == "fixture.unique_ordinary")
                self.assertFalse(ordinary_unique["chain_step"])
                self.assertEqual(ordinary_unique["route"], {"driver":"postgresql","queue":"default"})
                self.assertEqual(ordinary_unique["uniqueness"]["kind"], "active_scope")
                invalid = deepcopy(envelope)
                target = next(item for item in invalid["data"]["jobs"] if item["chain_step"])
                target["uniqueness"] = deepcopy(job["uniqueness"])
                self.assertFalse(schema.accepts(invalid))
            for incorrect in ([], ["BIG"], ["priority\n"], ["default"] * 2, [f"q{i}" for i in range(9)]):
                invalid = deepcopy(envelope)
                target = next(item["route"] for item in invalid["data"]["jobs"] if "destinations" in item["route"])
                target["destinations"] = incorrect
                self.assertFalse(schema.accepts(invalid))
            invalid = deepcopy(envelope)
            target = next(item for item in invalid["data"]["jobs"] if "destinations" in item["route"])
            target["route"]["queue"] += "\n"
            self.assertFalse(schema.accepts(invalid))
            for field, value in (
                ("chain_step", True),
                ("cursor-query", {"kind": "keyset_cursor",
                                   "encoding": "canonical_unpadded_base64url",
                                   "unknown_parameters": "reject",
                                   "duplicate_parameters": "reject",
                                   "parameters": {"cursor": {"type": "string", "required": False,
                                                              "min_bytes": 2, "max_bytes": 1536}}}),
            ):
                invalid = deepcopy(envelope)
                target = next(item for item in invalid["data"]["jobs"] if "destinations" in item["route"])
                target[field] = value
                self.assertFalse(schema.accepts(invalid))
            if mode == "routed-combined":
                invalid = deepcopy(envelope)
                target = next(item for item in invalid["data"]["jobs"] if "destinations" in item["route"])
                target["batch"] = next(item["batch"] for item in jobs if item["batch"]["kind"] == "independent")
                target["uniqueness"] = {"kind":"none"}
                self.assertFalse(schema.accepts(invalid))
            invalid = deepcopy(envelope)
            for item in invalid["data"]["jobs"]:
                item["route"] = {"driver": "postgresql", "queue": "default"}
            self.assertFalse(schema.accepts(invalid))

    def test_named_chain_inspection_contract(self):
        result = fixture("inspect", "--json", mode="routed-chains")
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        envelope = json.loads(result.stdout)
        schema = DiscoverySchema(json.loads(ROUTED_CHAIN_INSPECT_SCHEMA.read_bytes()))
        self.assertTrue(schema.accepts(envelope))
        manifest = envelope["data"]
        self.assertEqual(manifest["manifest_version"], 24)
        routes = fixture("routes", "--json", mode="routed-chains")
        self.assertEqual(routes.returncode, 0, routes.stderr.decode())
        published_routes = json.loads(routes.stdout)["data"]
        self.assertEqual(published_routes["manifest_version"], 13)
        self.assertEqual(published_routes["routes"], manifest["routes"])
        self.assertIn("packages", manifest)
        self.assertTrue(any(route.get("rate_limit") for route in manifest["routes"]))
        self.assertEqual([plan["name"] for plan in manifest["chains"]],
                         ["fixture.named_plan", "fixture.welcome"])
        named = next(plan for plan in manifest["chains"] if plan["name"] == "fixture.named_plan")
        self.assertEqual([step["queue"] for step in named["steps"]], ["default", "default"])
        self.assertEqual(named["on_failure"]["queue"], "priority")
        self.assertNotIn("on_success", named)
        mutations = (("queue", "priority\n"), ("payload", "yes"))
        for field, value in mutations:
            invalid = deepcopy(envelope)
            plan = next(plan for plan in invalid["data"]["chains"] if plan["name"] == "fixture.named_plan")
            plan["on_failure"][field] = value
            self.assertFalse(schema.accepts(invalid))

    def test_named_batch_inspection_contract(self):
        result = fixture("inspect", "--json", mode="routed-batches")
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        envelope = json.loads(result.stdout)
        schema = DiscoverySchema(json.loads(ROUTED_BATCH_INSPECT_SCHEMA.read_bytes()))
        self.assertTrue(schema.accepts(envelope))
        manifest = envelope["data"]
        self.assertEqual(manifest["manifest_version"], 25)
        self.assertIn("packages", manifest)
        self.assertIn("chains", manifest)
        self.assertNotIn("batches", manifest)
        named = next(job for job in manifest["jobs"] if job["name"] == "fixture.named_batch")
        self.assertEqual(named["route"]["destinations"], ["default", "priority"])
        self.assertEqual(named["batch"]["roles"], ["member", "success_callback", "failure_callback"])
        self.assertFalse(named["chain_step"])
        for field, value in (("chain_step", True), ("batch", {"kind": "none"}),
                             ("uniqueness", {"kind":"active_scope", "partition":["job_name","version","scope"],
                                             "release":"terminal_settlement"})):
            invalid = deepcopy(envelope)
            job = next(job for job in invalid["data"]["jobs"] if job["name"] == "fixture.named_batch")
            job[field] = value
            self.assertFalse(schema.accepts(invalid))

    def test_fixture_uses_its_own_declarations(self):
        result = fixture("inspect", "--json")
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        actual = json.loads(result.stdout)
        for field, expected in FIXTURE["data"].items():
            with self.subTest(projection=field):
                self.assertEqual(actual["data"][field], expected)
        self.envelope(result, FIXTURE)
        self.assertTrue(self.schema().accepts(actual))

    def test_fixture_rename_changes_metadata_and_actual_registration(self):
        for mode, registered, missing in (
            (None, "fixture:write", "fixture:renamed"),
            ("rename", "fixture:renamed", "fixture:write"),
        ):
            with self.subTest(mode=mode):
                expected = deepcopy(FIXTURE)
                expected["data"]["commands"][0]["name"] = registered
                self.envelope(fixture("inspect", "--json", mode=mode), expected)
                selected = fixture(registered, mode=mode)
                self.assertEqual((selected.returncode, selected.stdout, selected.stderr),
                                 (19, b"fixture operation ran 1 time\n", b""))
                unknown = fixture(missing, mode=mode)
                self.assertEqual((unknown.returncode, unknown.stdout), (124, b""))
                self.assertIn(f"unknown command '{missing}'".encode(), unknown.stderr)

    def test_empty_and_maximum_typed_manifests(self):
        empty = success("fixture-app", "2.3+Fixture", [], [], FIXTURE_COMMANDS)
        empty["data"]["manifest_version"] = 5
        empty["data"]["jobs"] = []
        empty["data"]["events"] = []
        actual = self.envelope(fixture("inspect", "--json", mode="empty"), empty)
        self.assertTrue(self.schema().accepts(actual))

        result = fixture("inspect", "--json", mode="max")
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        manifest = json.loads(result.stdout)
        self.assertEqual([r["path"] for r in manifest["data"]["routes"]],
                         [f"/r{index:03d}" for index in range(256)])
        self.assertEqual([m["version"] for m in manifest["data"]["migrations"]],
                         [f"{index:014d}" for index in range(1024)])
        self.assertEqual([c["name"] for c in manifest["data"]["commands"]],
                         [f"extra{index:03d}" for index in range(126)] +
                         ["fixture:write", "inspect"])
        schema = self.schema()
        self.assertTrue(schema.accepts(manifest))
        for collection in ("routes", "migrations", "commands"):
            with self.subTest(over_maximum=collection):
                values = manifest["data"][collection]
                values.append(values[-1])
                self.assertFalse(schema.accepts(manifest))
                values.pop()

    def test_foreign_queue_declaration_rejected_before_inspection(self):
        for args in (("inspect", "--json"), ("--version",), ("fixture:write",)):
            result = fixture(*args, mode="foreign-job")
            self.assertEqual((result.returncode, result.stdout, result.stderr),
                             (2, b"", b"invalid_event_registry: Invalid event registry\n"))

    def test_route_failure_has_no_partial_manifest(self):
        for mode in ("conflict", "too-many-routes"):
            with self.subTest(mode=mode):
                actual = self.envelope(fixture("inspect", "--json", mode=mode), ROUTE_ERROR, status=2)
                self.assertTrue(self.schema().accepts(actual))
                result = fixture("inspect", mode=mode)
                self.assertEqual((result.returncode, result.stdout, result.stderr),
                                 (2, b"", b"inspect: Invalid route registry\n"))

    def test_text_success_is_operation_and_pretty_data(self):
        result = run_cli(DEMO_EXE, "inspect")
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        header, data = result.stdout.split(b"\n", 1)
        self.assertEqual(header, b"inspect")
        self.assertTrue(data.startswith(b"{\n") and data.endswith(b"\n}\n"))
        self.assertEqual(json.loads(data), DEMO_LATEST["data"])

    def test_registration_help_and_parser_results(self):
        commands = DEMO_LATEST["data"]["commands"]
        top = run_cli(DEMO_EXE, "--help=plain")
        self.assertEqual((top.returncode, top.stderr), (0, b""))
        self.assertIn(b"framework-demo COMMAND", top.stdout)
        section = top.stdout.split(b"\nCOMMANDS\n", 1)[1].split(b"\nCOMMON OPTIONS\n", 1)[0]
        registered = re.findall(rb"^ {7}([a-z][-:a-z0-9_]*)(?: |$)", section, re.MULTILINE)
        self.assertEqual(sorted(name.decode() for name in registered), [c["name"] for c in commands])
        for entry in commands:
            with self.subTest(command=entry["name"]):
                help_result = run_cli(DEMO_EXE, entry["name"], "--help=plain")
                self.assertEqual((help_result.returncode, help_result.stderr), (0, b""))
                self.assertIn(b"SYNOPSIS", help_result.stdout)
                self.assertEqual(b"       --json\n" in help_result.stdout, entry["json_output"])
                self.assertEqual(b"       --pretend\n" in help_result.stdout, bool(entry["variants"]))
        plain = run_cli(DEMO_EXE, "inspect", "--help=plain")
        self.assertEqual(run_cli(DEMO_EXE, "inspect", "--json", "--help=plain").stdout, plain.stdout)
        for args in (("--version",), ("inspect", "--json", "--version")):
            version = run_cli(DEMO_EXE, *args)
            self.assertEqual((version.returncode, version.stdout, version.stderr),
                             (0, b"0.1.0-dev\n", b""))
        selected_help = run_cli(DEMO_EXE, "inspect", "--json", "--help=plain")
        self.assertEqual((selected_help.returncode, selected_help.stderr), (0, b""))
        self.assertIn(b"SYNOPSIS", selected_help.stdout)
        selected_version = run_cli(DEMO_EXE, "inspect", "--json", "--version")
        self.assertEqual((selected_version.returncode, selected_version.stdout, selected_version.stderr),
                         (0, b"0.1.0-dev\n", b""))
        for args, diagnostic in (
            (("inspect", "--json", "--force"), b"--force"),
            (("inspect", "--json", "unexpected"), b"unexpected"),
            (("missing-command", "--json"), b"unknown command 'missing-command'"),
        ):
            result = run_cli(DEMO_EXE, *args)
            with self.subTest(args=args):
                self.assertEqual((result.returncode, result.stdout), (124, b""))
                self.assertIn(diagnostic, result.stderr)

    def test_offline_bytes_in_read_only_cwd(self):
        baseline = run_cli(DEMO_EXE, "inspect", "--json")
        self.envelope(baseline, DEMO_LATEST)
        expected = baseline.stdout
        sentinel = "qualification-sentinel"
        # Dependency initialization is outside this guarantee. Vary only absent/valid
        # Caqti settings, and give the framework values it would reject if read.
        framework_settings = [
            {},
            {"FRAMEWORK_ENV": "development"},
            {"FRAMEWORK_ENV": ""},
            {"FRAMEWORK_ENV": f"{sentinel}-environment",
             "FRAMEWORK_DATABASE_URL": f"{sentinel}-runtime",
             "FRAMEWORK_ACCOUNTS_DATABASE_URL": f"{sentinel}-accounts",
             "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL": f"{sentinel}-producer",
             "FRAMEWORK_QUEUE_WORKER_DATABASE_URL": f"{sentinel}-worker",
             "FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL": f"{sentinel}-maintenance",
             "FRAMEWORK_MIGRATION_DATABASE_URL": f"{sentinel}-migration"},
        ]
        environments = [{**framework, **dependency}
                        for framework in framework_settings
                        for dependency in ({}, {"CAQTI_POOL_MAX_SIZE": "4"})]
        with tempfile.TemporaryDirectory(prefix="framework-discovery-") as owned:
            cwd = Path(owned)
            marker = cwd / "existing"
            marker.write_bytes(b"existing file\n")
            marker.chmod(0o444)
            cwd.chmod(0o555)
            try:
                original = file_state(cwd), file_state(marker)
                for _ in range(2):
                    for environment in environments:
                        result = run_cli(DEMO_EXE, "inspect", "--json", cwd=cwd, settings=environment)
                        self.assertEqual((result.returncode, result.stdout, result.stderr),
                                         (0, expected, b""))
                        self.assertNotIn(sentinel.encode(), result.stdout + result.stderr)
                        self.assertEqual(set(cwd.iterdir()), {marker})
                        self.assertEqual((file_state(cwd), file_state(marker)), original)
                        self.assertEqual(marker.read_bytes(), b"existing file\n")
            finally:
                cwd.chmod(0o700)


    # Spec Decision 4 rows (agent-dev-03 Task 7): what each registry
    # constructor declares for production.
    def capability_reply(self, *args, cwd=None, settings=None):
        result = run_cli(DEMO_EXE, "capabilities", "--json", *args, cwd=cwd, settings=settings)
        self.assertEqual((result.returncode, result.stderr), (0, b""), result)
        reply = json.loads(result.stdout)
        self.assertTrue(DiscoverySchema(json.loads(CAPABILITIES_SCHEMA.read_bytes())).accepts(reply), reply)
        self.assertEqual(result.stdout, (json.dumps(reply, separators=(",", ":")) + "\n").encode("ascii"))
        return result.stdout, reply["data"]

    def test_capabilities_row_for_every_registered_command(self):
        _, data = self.capability_reply()
        inspect = json.loads(run_cli(DEMO_EXE, "inspect", "--json").stdout)["data"]
        self.assertEqual(data["application"], inspect["application"])
        self.assertEqual(data["grant"], {"format": "framework.grant.v1", "algorithm": "ml-dsa-65",
                                         "option": "--grant", "key_setting": "FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE"})
        names = [row["name"] for row in data["commands"]]
        self.assertEqual(names, [entry["name"] for entry in inspect["commands"]])
        self.assertEqual(names, sorted(set(names), key=lambda name: name.encode()))
        self.assertIn("capabilities", names)
        # The contract itself rejects a repeated command row.
        contract = DiscoverySchema(json.loads(CAPABILITIES_SCHEMA.read_bytes()))
        repeated = json.loads(run_cli(DEMO_EXE, "capabilities", "--json").stdout)
        repeated["data"]["commands"].insert(1, repeated["data"]["commands"][0])
        self.assertFalse(contract.accepts(repeated))
        for row, entry in zip(data["commands"], inspect["commands"]):
            with self.subTest(command=row["name"]):
                self.assertEqual(row["effect"], entry["effect"])
                self.assertEqual([(v["flag"], v["effect"]) for v in row["variants"]],
                                 [(v["flag"], v["effect"]) for v in entry["variants"]])
                for scope in [row, *row["variants"]]:
                    self.assertEqual((scope["development"], scope["test"]), ({"admission": "none"},) * 2)
                    self.assertEqual(scope["production"].get("class") == "external", row["name"] in EXTERNAL)
                self.assertEqual("endpoints" in row, row["name"] == "outbound:check")
                self.assertEqual("programs" in row, row["name"] == "process:check")

    def test_capabilities_equal_the_registry_declarations(self):
        _, data = self.capability_reply()
        rows = {row["name"]: row for row in data["commands"]}
        none, refused = {"admission": "none"}, {"admission": "refused"}
        def grant(cls, force, audited=True, uses=1, lifetime=900, unattended=False, admission="grant"):
            return {"admission": admission, "class": cls, "force": force, "audited": audited,
                    "max_uses": uses, "max_lifetime_s": lifetime, "unattended": unattended}
        read = grant("read", False, uses=1024, lifetime=86400)
        migration, write = grant("migration", True), grant("write", True)
        previewed = [{"flag": "--pretend", "effect": "database_read", "development": none, "test": none,
                      "production": read}]
        expected = {
            "migrate": (migration, previewed), "migrate:rollback": (migration, previewed),
            "migrate:bootstrap": (migration, previewed), "migrate:index": (migration, previewed),
            "migrate:index-recover": (migration, []), "migrate:status": (read, []),
            "migrate:index-status": (read, []), "notes:create": (write, []), "notes:update": (write, []),
            "notes:delete": (write, []), "notes:find": (read, []), "notes:list": (read, []),
            "db:show": (read, []), "ops:status": (read, []), "serve": (refused, []),
            "make:migration": (none, []), "audit:key-init": (none, []), "inspect": (none, []),
            "capabilities": (none, []), "schema": (none, []),
            "outbound:check": (grant("external", True), []), "outbound:status": (none, []),
            "process:check": (grant("external", True), []), "process:status": (none, []),
            "audit:install": (grant("migration", True, admission="bootstrap"), []),
            "audit:upgrade": (migration, []), "audit:verify": (grant("read", False, audited=False, uses=1024,
                                                                     lifetime=86400), []),
        }
        for name, (production, variants) in expected.items():
            with self.subTest(command=name):
                self.assertEqual((rows[name]["production"], rows[name]["variants"]), (production, variants))
        local = [name for name in rows if name.startswith(("queue:", "event:"))]
        self.assertGreater(len(local), 5)
        for name in local:
            with self.subTest(command=name):
                self.assertEqual((rows[name]["production"], rows[name]["variants"]), (refused, []))
        # A row's production admission matches its effect.
        for row in data["commands"]:
            with self.subTest(command=row["name"]):
                admission = row["production"]["admission"]
                if row["effect"] in ("offline_read", "workspace_write"):
                    self.assertEqual(row["production"], none)
                elif row["effect"] == "listener":
                    self.assertEqual(row["production"], refused)
                else:
                    self.assertIn(admission, ("grant", "refused", "bootstrap"))

    def fixture_inspect(self, mode, declares=""):
        result = run_cli(FIXTURE_EXE, "inspect", "--json", settings={
            "DISCOVERY_FIXTURE_MODE": mode, "DISCOVERY_FIXTURE_DECLARES": declares})
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        return json.loads(result.stdout)

    def test_inspect_version_follows_the_declarations(self):
        v29, v30 = (DiscoverySchema(json.loads(path.read_bytes())) for path in (
            OUTBOUND_INSPECT_SCHEMA, PROCESS_INSPECT_SCHEMA))
        # Each registry adds its own field and raises the version; the rest is
        # the manifest of the application without it.
        endpoints, programs = {"outbound": OUTBOUND_ENDPOINTS}, {"programs": PROCESS_PROGRAMS}
        plain = self.fixture_inspect("language")["data"]
        self.assertEqual(plain["manifest_version"], 20)
        for declares, version, fields in (("endpoints", 29, endpoints), ("programs", 30, programs),
                                          ("endpoints programs", 30, {**endpoints, **programs})):
            with self.subTest(declares=declares):
                actual = self.fixture_inspect("language", declares)
                self.assertEqual(actual["data"], {**plain, "manifest_version": version, **fields})
                self.assertEqual((v29.accepts(actual), v30.accepts(actual)), (version == 29, version == 30))
        # Older routes: programs alone select the version, so the jobs are in
        # the vocabulary of that version too.
        for mode in ("none", "paged", "routed-chains", "routed-batches"):
            for declares in ("programs", "endpoints programs"):
                with self.subTest(mode=mode, declares=declares):
                    actual = self.fixture_inspect(mode, declares)
                    self.assertEqual(actual["data"]["manifest_version"], 30)
                    self.assertEqual(actual["data"]["programs"], PROCESS_PROGRAMS)
                    self.assertTrue(v30.accepts(actual))

    def test_every_inspect_output_has_its_own_versions_form(self):
        # Every application the fixture can be with endpoints, programs, both or neither. Its
        # two asset modes need files at startup and have no route form of their own.
        modes = ("none", "empty", "rename", "max", "route-catalog", "paged", "cursor", "numeric",
                 "slug", "language", "language-combined", "json-api", "json-api-numbered", "package-resource", "unique",
                 "chain", "registered-chain", "batch", "routed", "routed-combined", "routed-chains", "routed-batches")
        schemas = {}
        for mode in modes:
            for declares, least in (("", 1), ("endpoints", 29), ("programs", 30), ("endpoints programs", 30)):
                with self.subTest(mode=mode, declares=declares):
                    actual = self.fixture_inspect(mode, declares)
                    version = actual["data"]["manifest_version"]
                    self.assertGreaterEqual(version, least)
                    if version not in schemas:
                        path = PROCESS_INSPECT_SCHEMA.parent / f"inspect-output-v{version}.schema.json"
                        schemas[version] = DiscoverySchema(json.loads(path.read_bytes()))
                    self.assertTrue(schemas[version].accepts(actual), version)

    def test_process_programs_in_inspect(self):
        schema = DiscoverySchema(json.loads(PROCESS_INSPECT_SCHEMA.read_bytes()))
        actual = json.loads(run_cli(DEMO_EXE, "inspect", "--json").stdout)
        self.assertEqual(actual["data"]["programs"], PROCESS_PROGRAMS)
        accepted, refused = program_forms()
        for value in accepted:
            actual["data"]["programs"] = [value]
            self.assertTrue(schema.accepts(actual), value)
        for value in refused:
            actual["data"]["programs"] = [value]
            self.assertFalse(schema.accepts(actual), value)
        for programs in ([], PROCESS_PROGRAMS[:1] * 2):
            actual["data"]["programs"] = programs
            self.assertFalse(schema.accepts(actual), programs)
        del actual["data"]["programs"]
        self.assertFalse(schema.accepts(actual))

    def test_outbound_endpoints_in_inspect(self):
        schema = DiscoverySchema(json.loads(OUTBOUND_INSPECT_SCHEMA.read_bytes()))
        actual = self.fixture_inspect("language", "endpoints")
        self.assertEqual(actual["data"]["outbound"], OUTBOUND_ENDPOINTS)
        self.assertTrue(schema.accepts(actual))
        def declared(**changes):
            value = deepcopy(OUTBOUND_ENDPOINTS[0])
            value.update(changes)
            return value
        # Every form Registry.manifest can print, and nothing outside the
        # bounds of Endpoint.declare.
        internal = declared(**{"class": "internal"}, ranges=["10.0.0.0/8", "::1/128", "2001:db8::/32"])
        for value in (internal, declared(methods=["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]),
                      declared(path_prefix="/v1/a.b~c/"), declared(credential_headers=["x-api-key"]),
                      declared(redirects={"policy": "declared", "max_hops": 10}),
                      declared(retries={"policy": "idempotent", "attempts": 5, "base_backoff_ms": 1,
                                        "max_backoff_ms": 60000, "statuses": [408, 425, 429, 500, 502, 503, 504]}),
                      declared(retries={"policy": "idempotent", "attempts": 2, "base_backoff_ms": 1,
                                        "max_backoff_ms": 1, "statuses": []})):
            actual["data"]["outbound"] = [value]
            self.assertTrue(schema.accepts(actual), value)
        limits, timeouts = OUTBOUND_ENDPOINTS[0]["limits"], OUTBOUND_ENDPOINTS[0]["timeouts_ms"]
        for value in (declared(scheme="http"), declared(host="127.0.0.1"), declared(host="Localhost"), declared(port=0),
                      declared(port=65536), declared(name="Status"), declared(name="status-"), declared(methods=[]),
                      declared(methods=["GET", "GET"]), declared(methods=["TRACE"]), declared(path_prefix="health"),
                      declared(path_prefix="/health"), declared(**{"class": "public"}),
                      declared(ranges=["10.0.0.0/8"]), dict(internal, ranges=[]), declared(max_concurrent=0),
                      declared(max_concurrent=65), declared(limits=dict(limits, max_response_body=67108865)),
                      declared(limits=dict(limits, max_response_head=255)),
                      declared(timeouts_ms=dict(timeouts, total=600001)), declared(timeouts_ms=dict(timeouts, idle=0)),
                      declared(redirects={"policy": "declared", "max_hops": 11}),
                      declared(redirects={"policy": "refuse", "max_hops": 1}),
                      declared(retries={"policy": "idempotent", "attempts": 6, "base_backoff_ms": 1,
                                        "max_backoff_ms": 1, "statuses": []}),
                      declared(root_sha256="a" * 64), declared(url="https://localhost/")):
            actual["data"]["outbound"] = [value]
            self.assertFalse(schema.accepts(actual), value)
        actual["data"]["outbound"] = OUTBOUND_ENDPOINTS[:1] * 2
        self.assertFalse(schema.accepts(actual))
        del actual["data"]["outbound"]
        self.assertFalse(schema.accepts(actual))

    def test_outbound_capabilities(self):
        _, data = self.capability_reply()
        [row, process] = [row for row in data["commands"] if row["effect"] == "external_effect"]
        self.assertEqual((row["name"], process["name"]), EXTERNAL)
        self.assertEqual(row["endpoints"], [{"name": entry["name"], "class": entry["class"]}
                                            for entry in OUTBOUND_ENDPOINTS])
        contract = DiscoverySchema(json.loads(CAPABILITIES_SCHEMA.read_bytes()))
        reply = json.loads(run_cli(DEMO_EXE, "capabilities", "--json").stdout)
        place = [entry["name"] for entry in reply["data"]["commands"]].index("outbound:check")
        def accepts(**changes):
            amended = deepcopy(reply)
            entry = amended["data"]["commands"][place]
            for key, value in changes.items():
                if value is None:
                    del entry[key]
                else:
                    entry[key] = value
            return contract.accepts(amended)
        self.assertTrue(accepts())
        self.assertTrue(accepts(production={"admission": "refused"}))
        write = dict(row["production"], **{"class": "write"})
        for changes in ({"endpoints": None}, {"endpoints": []}, {"effect": "database_write"},
                        {"effect": "offline_read"}, {"production": {"admission": "none"}}, {"production": write},
                        {"production": dict(row["production"], max_uses=2)},
                        {"production": dict(row["production"], max_lifetime_s=901)},
                        {"production": dict(row["production"], force=False)},
                        {"production": dict(row["production"], unattended=True)},
                        {"endpoints": [{"name": "status-local", "class": "public"}]},
                        {"endpoints": [dict(row["endpoints"][0], host="localhost")]}):
            self.assertFalse(accepts(**changes), changes)
        # No other effect may carry the external class or endpoints.
        for name in ("notes:create", "outbound:status", "process:status"):
            amended = deepcopy(reply)
            entry = next(entry for entry in amended["data"]["commands"] if entry["name"] == name)
            entry["production"] = row["production"]
            self.assertFalse(contract.accepts(amended), name)
            amended = deepcopy(reply)
            entry = next(entry for entry in amended["data"]["commands"] if entry["name"] == name)
            entry["endpoints"] = row["endpoints"]
            self.assertFalse(contract.accepts(amended), name)

    def test_process_capabilities(self):
        _, data = self.capability_reply()
        rows = {row["name"]: row for row in data["commands"]}
        row = rows["process:check"]
        self.assertEqual(row["programs"], PROCESS_PROGRAMS)
        contract = DiscoverySchema(json.loads(CAPABILITIES_SCHEMA.read_bytes()))
        def accepts(name="process:check", without=(), **changes):
            commands = [changed(entry, **(changes if entry["name"] == name else {})) for entry in data["commands"]
                        if entry["name"] not in without]
            return contract.accepts({"schema_version": 1, "operation": "capabilities", "ok": True,
                                     "data": dict(data, commands=commands)})
        # Rows with programs, with endpoints, with both and with neither.
        for without in ((), ("outbound:check",), ("process:check",), EXTERNAL):
            self.assertTrue(accepts(without=without), without)
        endpoints = rows["outbound:check"]["endpoints"]
        self.assertTrue(accepts(production={"admission": "refused"}))
        for changes in ({"programs": None}, {"programs": []}, {"endpoints": endpoints}, {"effect": "database_write"},
                        {"programs": PROCESS_PROGRAMS[:1] * 2}, {"production": {"admission": "none"}},
                        {"production": dict(row["production"], max_uses=2)}):
            self.assertFalse(accepts(**changes), changes)
        # One command has one kind of list, and no other effect has any.
        self.assertTrue(accepts("process:check", programs=None, endpoints=endpoints))
        for name in ("notes:create", "notes:list", "process:status", "serve"):
            self.assertFalse(accepts(name, programs=PROCESS_PROGRAMS), name)
        accepted, refused = program_forms()
        for program in accepted:
            self.assertTrue(accepts(programs=[program]), program)
        for program in refused:
            self.assertFalse(accepts(programs=[program]), program)

    def test_program_discovery_reads_no_operator_setting(self):
        # With settings that process:status refuses, the offline reads print the
        # same bytes as without any, and touch nothing.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / "work").mkdir(mode=0o700)
            tool = root / "tool-sentinel"
            tool.write_text("not a guard")
            tool.chmod(0o500)
            programs = root / "programs-sentinel.txt"
            programs.write_text("framework.process.programs.v1\nprogram=other path=/nowhere/sentinel sha256=" + "0" * 64 + "\n")
            programs.chmod(0o600)
            settings = {"FRAMEWORK_PROCESS_GUARD": str(tool), "FRAMEWORK_PROCESS_WORK_DIRECTORY": str(root / "work"),
                        "FRAMEWORK_PROCESS_PROGRAM_FILE": str(programs)}
            before = sorted(root.rglob("*"))
            for args in (("inspect", "--json"), ("capabilities", "--json"), ("schema", "--operation", "process:status", "--json"),
                         ("process:check", "--help=plain")):
                plain, configured = (run_cli(DEMO_EXE, *args, settings=extra) for extra in ({}, settings))
                self.assertEqual((configured.returncode, configured.stdout, configured.stderr),
                                 (0, plain.stdout, b""), args)
                self.assertNotIn(b"sentinel", configured.stdout)
            self.assertEqual(sorted(root.rglob("*")), before)
            # Control: a command that reads the settings says so.
            unset, refused = (run_cli(DEMO_EXE, "process:status", "--json", settings=extra) for extra in ({}, settings))
            self.assertNotEqual(unset.stdout, refused.stdout)

    def test_process_status_contract(self):
        contract = DiscoverySchema(json.loads(PROCESS_STATUS_SCHEMA.read_bytes()))
        published = json.loads(run_cli(DEMO_EXE, "schema", "--operation", "process:status", "--json").stdout)
        self.assertEqual(published["data"], {"contract": "process-status-output-v1", "document":
                                             json.loads(PROCESS_STATUS_SCHEMA.read_bytes())})
        def reply(data):
            return {"schema_version": 1, "operation": "process:status", "ok": True, "data": data}
        # Without operator settings nothing is started and every program is
        # disabled; the command needs neither the environment nor a grant.
        with tempfile.TemporaryDirectory() as empty:
            for environment in ({}, {"FRAMEWORK_ENV": "production"}, {"FRAMEWORK_ENV": "test"}):
                result = run_cli(DEMO_EXE, "process:status", "--json", cwd=empty, settings=environment)
                expected = reply([{"name": program["name"], "disabled": "not_configured"} for program in PROCESS_PROGRAMS])
                self.assertTrue(contract.accepts(self.envelope(result, expected)))
            self.assertEqual(list(Path(empty).iterdir()), [])
        for settings in ({"FRAMEWORK_PROCESS_GUARD": "/nowhere/qualification-sentinel"},
                         {"FRAMEWORK_PROCESS_GUARD": "relative", "FRAMEWORK_PROCESS_WORK_DIRECTORY": "/w",
                          "FRAMEWORK_PROCESS_PROGRAM_FILE": "/p"}):
            result = run_cli(DEMO_EXE, "process:status", "--json", settings=settings)
            self.assertEqual((result.returncode, result.stderr), (2, b""))
            error = json.loads(result.stdout)
            self.assertTrue(contract.accepts(error))
            self.assertEqual(error["error"]["code"], "invalid_configuration")
            self.assertNotIn(b"sentinel", result.stdout)
        linux = {"name": "a", "cleanup": "tree_clean", "address_space_limit": True}
        mac = {"name": "a", "cleanup": "group_clean", "address_space_limit": False}
        for data in ([linux], [mac], *([{"name": "a", "disabled": label}] for label in PROCESS_DISABLED_LABELS)):
            self.assertTrue(contract.accepts(reply(data)), data)
        for entry in (dict(linux, cleanup="group_clean"), dict(mac, cleanup="tree_clean"), dict(linux, cleanup="clean"),
                      dict(linux, disabled="changed"), dict(linux, path="/x"), {"name": "a"},
                      {"name": "a", "disabled": "unknown"}, {"name": "a", "disabled": "changed", "sha256": "0" * 64}):
            self.assertFalse(contract.accepts(reply([entry])), entry)

    def test_outbound_status_contract(self):
        contract = DiscoverySchema(json.loads(OUTBOUND_STATUS_SCHEMA.read_bytes()))
        published = json.loads(run_cli(DEMO_EXE, "schema", "--operation", "outbound:status", "--json").stdout)
        self.assertEqual(published["data"], {"contract": "outbound-status-output-v1", "document":
                                             json.loads(OUTBOUND_STATUS_SCHEMA.read_bytes())})
        def reply(data):
            return {"schema_version": 1, "operation": "outbound:status", "ok": True, "data": data}
        # Without operator settings every endpoint is disabled; the command
        # needs neither the environment nor a grant.
        with tempfile.TemporaryDirectory() as empty:
            for environment in ({}, {"FRAMEWORK_ENV": "production"}, {"FRAMEWORK_ENV": "test"}):
                result = run_cli(DEMO_EXE, "outbound:status", "--json", cwd=empty, settings=environment)
                expected = reply([{"name": name, "disabled": "not_configured"}
                                  for name in ("status-local", "status-other")])
                self.assertTrue(contract.accepts(self.envelope(result, expected)))
            self.assertEqual(list(Path(empty).iterdir()), [])
        for settings in ({"FRAMEWORK_OUTBOUND_HELPER": "/nowhere/qualification-sentinel"},
                         {"FRAMEWORK_OUTBOUND_HELPER": "relative", "FRAMEWORK_OUTBOUND_WORK_DIRECTORY": "/w",
                          "FRAMEWORK_OUTBOUND_TRUST_FILE": "/t"}):
            result = run_cli(DEMO_EXE, "outbound:status", "--json", settings=settings)
            self.assertEqual((result.returncode, result.stderr), (2, b""))
            error = json.loads(result.stdout)
            self.assertTrue(contract.accepts(error))
            self.assertEqual(error["error"]["code"], "invalid_configuration")
            self.assertNotIn(b"sentinel", result.stdout)
        ready = {"name": "a", "root_sha256": "0" * 64, "revocation": "no_revocation"}
        for data in ([ready], [dict(ready, revocation={"crl": "f" * 64})],
                     *([{"name": "a", "disabled": label}] for label in DISABLED_LABELS)):
            self.assertTrue(contract.accepts(reply(data)), data)
        for entry in (dict(ready, disabled="not_configured"), {"name": "a", "disabled": "unknown"}, {"name": "a"},
                      dict(ready, root_sha256="A" * 64), dict(ready, root_sha256="0" * 63),
                      dict(ready, root_sha256="0" * 64 + "\n"), dict(ready, revocation="none"),
                      dict(ready, revocation={"crl": "f" * 64, "path": "/x"}), dict(ready, path="/x"),
                      {"name": "a", "root_sha256": "0" * 64},
                      {"name": "a", "disabled": "crl_stale", "root_sha256": "0" * 64}):
            self.assertFalse(contract.accepts(reply([entry])), entry)

    def test_external_help_lists_every_exit_status(self):
        def exits(name):
            text = run_cli(DEMO_EXE, name, "--help=plain").stdout.decode()
            section = text.split("\nEXIT STATUS\n")[1].split("\nSEE ALSO\n")[0]
            entries = re.split(r"\n {7}(?=\d+ )", section)[1:]
            return {int(code): " ".join(rest.split()) for code, rest in (e.split(maxsplit=1) for e in entries)}
        # The codes and names of docs/discovery.md, "Outbound commands" and "Process commands"; 124 and
        # 125 are Cmdliner's. Cmdliner's 123 is never returned by these commands.
        for name, expected in {
                "outbound:check": {0: ["is ok"], 1: ["calls_failed"],
                                   2: ["invalid_outbound_selection", "invalid_environment", "invalid_configuration"],
                                   3: ["production_guard", "grant"], 4: ["audit", "before any call"],
                                   5: ["outcome_unknown", "operation_failed"], 124: ["command line"], 125: ["internal"]},
                "outbound:status": {0: ["disabled"], 2: ["invalid_configuration"], 5: ["operation_failed"],
                                    124: ["command line"], 125: ["internal"]},
                "process:check": {0: ["is ok"], 1: ["runs_failed"],
                                  2: ["invalid_process_selection", "invalid_environment", "invalid_configuration"],
                                  3: ["production_guard", "grant"], 4: ["audit", "before any run"],
                                  5: ["outcome_unknown", "still be running", "operation_failed"], 124: ["command line"],
                                  125: ["internal"]},
                "process:status": {0: ["disabled"], 2: ["invalid_configuration"], 5: ["operation_failed"],
                                   124: ["command line"], 125: ["internal"]}}.items():
            listed = exits(name)
            self.assertEqual(sorted(listed), sorted(expected), name)
            for code, words in expected.items():
                for word in words:
                    self.assertIn(word, listed[code], (name, code))
        # Every other command keeps Cmdliner's own list.
        self.assertEqual(sorted(exits("inspect")), [0, 123, 124, 125])

    def test_capabilities_offline_bytes_without_connection(self):
        expected, _ = self.capability_reply()
        sentinel = "qualification-sentinel"
        # A socket path must fit sun_path (104 bytes on macOS), so the
        # socket directory is short.
        with tempfile.TemporaryDirectory(prefix="fwcap-") as owned, \
                tempfile.TemporaryDirectory(prefix="fwcap-", dir="/tmp" if os.path.isdir("/tmp") else None) as short:
            root = Path(owned)
            # Every database setting names a listening private socket; an
            # attempt to connect would be accepted and is checked below.
            sockets = Path(short)
            sockets.chmod(0o700)
            import socket as socket_module
            listener = socket_module.socket(socket_module.AF_UNIX, socket_module.SOCK_STREAM)
            listener.bind(str(sockets / ".s.PGSQL.5432"))
            listener.listen(16)
            listener.setblocking(False)
            url = f"postgresql:///{sentinel}?host={sockets}&user={sentinel}"
            hostile = {"FRAMEWORK_ENV": "production", "FRAMEWORK_DATABASE_URL": url,
                       "FRAMEWORK_MIGRATION_DATABASE_URL": url, "FRAMEWORK_ACCOUNTS_DATABASE_URL": url,
                       "FRAMEWORK_MONITOR_DATABASE_URL": url, "FRAMEWORK_AUDIT_WRITER_DATABASE_URL": url,
                       "FRAMEWORK_AUDIT_READER_DATABASE_URL": url,
                       "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL": url,
                       "FRAMEWORK_AUDIT_KEY_FILE": str(root / f"{sentinel}-seed"),
                       "FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE": str(root / f"{sentinel}-operator"),
                       "FRAMEWORK_AUDIT_PUBLIC_KEY_FILE": str(root / f"{sentinel}-audit")}
            cwd = root / "cwd"
            cwd.mkdir()
            marker = cwd / "existing"
            marker.write_bytes(b"existing file\n")
            marker.chmod(0o444)
            cwd.chmod(0o555)
            try:
                original = file_state(cwd), file_state(marker)
                for settings in ({}, {"FRAMEWORK_ENV": "development"}, {"FRAMEWORK_ENV": f"{sentinel}-env"},
                                 hostile, {**hostile, "CAQTI_POOL_MAX_SIZE": "4"}):
                    for directory in (None, cwd):
                        output, _ = self.capability_reply(cwd=directory, settings=settings)
                        self.assertEqual(output, expected)
                        self.assertNotIn(sentinel.encode(), output)
                        self.assertEqual((file_state(cwd), file_state(marker)), original)
                with self.assertRaises(BlockingIOError):
                    listener.accept()
                text = run_cli(DEMO_EXE, "capabilities", cwd=cwd, settings=hostile)
                self.assertEqual((text.returncode, text.stderr), (0, b""))
                self.assertTrue(text.stdout.startswith(b"capabilities\n"))
            finally:
                cwd.chmod(0o700)
                listener.close()

    def test_linked_post_in_both_operations(self):
        def run(operation, *flags):
            result = fixture(operation, *flags, mode="route-catalog")
            self.assertEqual((result.returncode, result.stderr), (0, b""))
            return result.stdout

        inspect = json.loads(run("inspect", "--json"))["data"]
        routes = json.loads(run("routes", "--json"))["data"]
        self.assertEqual(routes, {"manifest_version": 3, "routes": FIXTURE["data"]["routes"]})
        self.assertEqual(inspect["routes"], routes["routes"])
        self.assertIn(b"POST /z/submit [protected: fixture.submit]\n", run("routes"))


class SchemaTests(unittest.TestCase):
    def test_frozen_v4(self):
        schema = DiscoverySchema(json.loads(SCHEMA_V4_PATH.read_bytes()))
        for snapshot in (DEMO_V4, FIXTURE_V4, ROUTE_ERROR):
            self.assertTrue(schema.accepts(snapshot))
        self.assertFalse(schema.accepts(DEMO))
        added_query = deepcopy(FIXTURE_V4)
        added_query["data"]["routes"][1]["query"] = numbered_query(2)
        self.assertFalse(schema.accepts(added_query))

    def test_only_public_get_supports_numbered_queries(self):
        manifest = deepcopy(FIXTURE)
        routes = manifest["data"]["routes"]
        contract = routes[1]["query"] = numbered_query(25)
        self.assertTrue(self.schema.accepts(manifest))
        for i in (0, 2):
            routes[i]["query"] = contract
            self.assertFalse(self.schema.accepts(manifest))
            del routes[i]["query"]
        routes[1]["access"] = {"kind": "protected", "policy": "p"}
        self.assertFalse(self.schema.accepts(manifest))

    def test_numbered_query_bounds_and_closed_fields(self):
        manifest = deepcopy(FIXTURE)
        manifest["data"]["routes"][1]["query"] = numbered_query(25)
        path = ("data", "routes", 1, "query")
        for field, lawful, invalid in [
            (("parameters", "page", "default"), [1], [True, 0, 2]),
            (("parameters", "page", "maximum"), [10000], [10001]),
            (("parameters", "per_page", "default"), [1, 100], [False, 0, 101, "25"]),
            (("parameters", "per_page", "minimum"), [1], [0]),
            (("parameters", "per_page", "required"), [False], [True, 0]),
            (("encoding",), ["canonical_unsigned_decimal"], ["form"]),
            (("unknown_parameters",), ["reject"], ["allow"]),
        ]:
            self.check_field((*path, *field), lawful, invalid, manifest)
        for member in [("parameters",), ("parameters", "per_page"), ("parameters", "page", "type")]:
            copy = deepcopy(manifest)
            target = copy["data"]["routes"][1]["query"]
            for key in member[:-1]:
                target = target[key]
            del target[member[-1]]
            self.assertFalse(self.schema.accepts(copy))

    def test_frozen_v3(self):
        schema = DiscoverySchema(json.loads(SCHEMA_V3_PATH.read_bytes()))
        for snapshot in (DEMO_V3, FIXTURE_V3, ROUTE_ERROR):
            self.assertTrue(schema.accepts(snapshot))
        self.assertFalse(schema.accepts(DEMO))

    def test_event_contracts(self):
        events = FIXTURE["data"]["events"]
        self.check_field(("data", "events"), [[], events], [events * 65])
        first = ("data", "events", 0, "listeners", 0)
        self.check_field((*first, "slot"), [0, 7], [8, -1, True])
        self.check_field((*first, "order"), [0, 65535], [65536, -1, True])
        self.check_field((*first, "delivery"), ["synchronous"], ["queued", "remote"])
        self.check_field(("data", "events", 0, "listeners", 1, "delivery"), ["queued"], ["synchronous"])
        self.check_field(("data", "events", 0, "listeners"), [events[0]["listeners"]], [[], [events[0]["listeners"][0]] * 9])

    def test_frozen_v2(self):
        schema = DiscoverySchema(json.loads(SCHEMA_V2_PATH.read_bytes()))
        for snapshot in (DEMO_V2, FIXTURE_V2, ROUTE_ERROR):
            self.assertTrue(schema.accepts(snapshot))
        self.assertFalse(schema.accepts(DEMO))

    def test_frozen_v1(self):
        schema = DiscoverySchema(json.loads(SCHEMA_V1_PATH.read_bytes()))
        for snapshot in (DEMO_V1, FIXTURE_V1, ROUTE_ERROR):
            self.assertTrue(schema.accepts(snapshot))
        self.assertFalse(schema.accepts(DEMO))
        old_version_with_post = deepcopy(FIXTURE)
        old_version_with_post["data"]["manifest_version"] = 1
        self.assertFalse(schema.accepts(old_version_with_post))

    def setUp(self):
        self.document = json.loads(SCHEMA_PATH.read_bytes())
        self.schema = DiscoverySchema(self.document)

    def check_field(self, path, lawful, malformed, envelope=FIXTURE):
        instance = deepcopy(envelope)
        target = instance
        for field in path[:-1]:
            target = target[field]
        for accepted, values in ((True, lawful), (False, malformed)):
            for value in values:
                with self.subTest(path=path, value=value, accepted=accepted):
                    target[path[-1]] = value
                    self.assertEqual(self.schema.accepts(instance), accepted)

    def test_job_and_row_lock_contracts(self):
        index = next(i for i, cmd in enumerate(DEMO["data"]["commands"]) if cmd["name"] == "queue:status")
        self.check_field(("data", "commands", index, "effect"), ["database_read"], ["offline_read"], DEMO)
        self.check_field(("data", "commands", index, "row_locks"), [["submission_gate", "present_job"]],
                         [[], ["present_job"], ["present_job", "submission_gate"]], DEMO)
        self.check_field(("data", "jobs", 0, "version"), [1, 65535], [0, 65536, True])
        self.check_field(("data", "jobs", 0, "payload", "codes"), [["A", "b"]], [[], ["x", "x"], ["x" * 33], ["\n"]])
        self.check_field(("data", "jobs"), [[], FIXTURE["data"]["jobs"]], [[FIXTURE["data"]["jobs"][0]] * 65])

    def test_published_scalar_patterns_and_lengths(self):
        defs = self.document["$defs"]
        app = defs["application"]["properties"]
        migration = defs["migration"]["properties"]
        reason = defs["access"]["oneOf"][0]["properties"]["reason"]
        fields = [
            (("application", "name"), defs["command-name"],
             ["a", "a9_b-c0:d_e", "a" * 64], ["", "a" * 65, "a:9", "a.b", "-a", "a::b"]),
            (("application", "version"), app["version"],
             ["x", "AZ09.+_-", "+" * 64], ["", "x" * 65, "v:1", "v 1", "é"]),
            (("commands", 0, "name"), defs["command-name"],
             ["a", "a_x:y-z", "a" * 64], ["", "a" * 65, "a:-x", "A", "à"]),
            (("routes", 0, "name"), defs["route-identifier"],
             ["r", "r._-", "r" * 64], ["", "r" * 65, "_r", "r:head", "R"]),
            (("routes", 0, "access", "policy"), defs["route-identifier"],
             ["p", "p._-", "p" * 64], ["", "p" * 65, "_p", "p:x", "P"]),
            (("routes", 1, "access", "reason"), reason,
             ["x", " x ", FIXTURE_REASON, "x" * 128], ["", " " * 8, "x" * 129, "a\x7f", "é"]),
            (("routes", 0, "path"), defs["route-path"],
             ["/", "/.well-known/a..b/~a", "/" + "r" * 255],
             ["", "relative", "/x/", "//x", "/x//y", "/x/./y", "/x/../y", "/.",
              "/x/..", "/x%2f", "/x?y", "/x#y", "/x\\y", "/x y", "/é", "/" + "r" * 256]),
            (("migrations", 0, "version"), migration["version"],
             ["01234567890123"], ["1" * 13, "1" * 15, "١" * 14]),
            (("migrations", 0, "name"), migration["name"],
             ["_", "_table9", "m" * 63], ["", "m" * 64, "9table", "table.new", "Table"]),
            (("migrations", 0, "checksum"), migration["checksum"],
             ["a123" * 16], ["a" * 63, "a" * 65, "A" * 64, "g" * 64]),
        ]
        for path, field_schema, lawful, malformed in fields:
            ending = lawful[0] + "\n"
            self.check_field(("data", *path), lawful, [*malformed, ending])
            # Test the public pattern separately, so a field's maxLength cannot
            # mask an end-anchor bug for a fixed-width grammar.
            pattern = DiscoverySchema({"pattern": field_schema["pattern"]})
            with self.subTest(trailing_newline=path):
                self.assertTrue(pattern.accepts(lawful[0]))
                self.assertFalse(pattern.accepts(ending))

    def test_closed_shapes_and_cross_field_rules(self):
        for envelope in (DEMO, FIXTURE, ROUTE_ERROR):
            self.assertTrue(self.schema.accepts(envelope))
        self.check_field(("schema_version",), [1, 1.0], [True, 2, "1"])
        self.check_field(("operation",), ["inspect"], ["routes", 1])
        self.check_field(("ok",), [True], [1, False, None])
        self.check_field(("data", "manifest_version"), [5, 5.0], [True, 1, 2, 3, 4])
        self.check_field(("data", "commands"), [FIXTURE_COMMANDS], [[], {}])
        self.check_field(("data", "migrations", 0, "reversible"), [True, False], [1, 0, "true"])
        self.check_field(("data", "commands", 0, "json_output"), [True, False], [1, 0, None])
        self.check_field(("data", "routes", 0, "method"), ["GET", "HEAD"], ["get", "POST"])
        self.check_field(("data", "routes", 1, "method"), ["GET"], ["HEAD", "POST"])
        self.check_field(("data", "routes", 0, "csrf"), ["safe_method"], ["required"])
        self.check_field(("data", "routes", 0, "access"), [{"kind": "protected", "policy": "p"}],
                         [{"kind": "protected", "reason": "r"}, {"kind": "internal", "policy": "p"}])
        self.check_field(("data", "routes", 1, "access"), [{"kind": "public", "reason": "ok"}],
                         [{"kind": "public", "policy": "p"}, {"kind": "public", "reason": "r", "policy": "p"}])
        self.check_field(("data", "routes", 1, "csrf"), ["safe_method"], ["required"])
        self.check_field(("data", "routes", 2, "method"), ["POST"], ["GET", "HEAD"])
        self.check_field(("data", "routes", 2, "csrf"), ["required"], ["safe_method"])
        self.check_field(("data", "routes", 2, "access"), [{"kind": "protected", "policy": "p"}],
                         [{"kind": "public", "reason": "r"}])
        migrate = next(i for i, entry in enumerate(DEMO["data"]["commands"]) if entry["name"] == "migrate")
        variant = {"flag": "--pretend", "effect": "database_read"}
        self.check_field(("data", "commands", migrate, "effect"), ["database_write"],
                         ["unreviewed", "offline_read", "database_read"], DEMO)
        self.check_field(("data", "commands", migrate, "variants"), [[], [variant]],
                         [[variant, variant], [{"flag": "--force", "effect": "database_read"}],
                          [{"flag": "--pretend", "effect": "database_write"}], [None]], DEMO)
        self.check_field(("data", "commands", 0, "variants"), [[]], [[variant]])
        self.check_field(("error", "code"), ["invalid_route_registry"], ["invalid_environment"], ROUTE_ERROR)
        self.check_field(("error", "message"), ["Invalid route registry"], ["Untrusted"], ROUTE_ERROR)

        locations = [
            (DEMO, ()), (DEMO, ("data",)), (DEMO, ("data", "application")),
            (DEMO, ("data", "routes", 0)), (DEMO, ("data", "routes", 0, "access")),
            (DEMO, ("data", "routes", 2, "access")), (DEMO, ("data", "migrations", 0)),
            (DEMO, ("data", "commands", 0)), (DEMO, ("data", "commands", migrate, "variants", 0)),
            (DEMO, ("data", "jobs", 0)), (DEMO, ("data", "jobs", 0, "payload")),
            (DEMO, ("data", "jobs", 0, "route")), (ROUTE_ERROR, ("error",)),
        ]
        for envelope, path in locations:
            instance = deepcopy(envelope)
            target = instance
            for field in path:
                target = target[field]
            with self.subTest(extra_property=path):
                target["unexpected"] = "extra"
                self.assertFalse(self.schema.accepts(instance))
                del target["unexpected"]
            for field, value in list(target.items()):
                with self.subTest(missing_field=(*path, field)):
                    del target[field]
                    self.assertFalse(self.schema.accepts(instance))
                    target[field] = value
        self.assertFalse(self.schema.accepts({**DEMO, "error": ROUTE_ERROR["error"]}))
        self.assertFalse(self.schema.accepts({**ROUTE_ERROR, "data": DEMO["data"]}))

    def test_helper_assertions_distinguish_values(self):
        cases = [
            ({"type": "integer"}, [1, 1.0, -5.0], [True, 1.1, "1", None]),
            ({"type": "boolean"}, [True, False], [0, 1]),
            ({"type": "object"}, [{}, {"n": 1}], [[], "object"]),
            ({"type": "array"}, [[], [1]], [{}, "array"]),
            ({"type": "string"}, ["", "text"], [1, []]),
            ({"const": 1}, [1, 1.0], [True, "1", 0]),
            ({"const": [True, {"n": 2}]}, [[True, {"n": 2.0}]], [[1, {"n": 2}]]),
            ({"enum": [0, True]}, [0.0, True], [False, 1, "0"]),
            ({"required": ["present"]}, [{"present": None}], [{}]),
            ({"properties": {"n": {"const": 1}}}, [{}, {"n": 1}], [{"n": "1"}]),
            ({"properties": {"n": {}}, "additionalProperties": False}, [{"n": 1}], [{"x": 1}]),
            ({"oneOf": [{"type": "integer"}, {"const": 1}]}, [2], [1, "x"]),
            ({"items": {"type": "string"}}, [[], [""], ["x", "y"]], [["x", 1]]),
            ({"contains": {"const": 1}, "items": {"type": "integer"}}, [[1], [2, 1]], [[], [2], [1, "2"]]),
            ({"minItems": 1}, [[1]], [[]]),
            ({"maxItems": 1}, [[], [1]], [[1, 2]]),
            ({"minLength": 1}, ["x"], [""]),
            ({"maxLength": 1}, ["é"], ["xx"]),
            ({"pattern": "b"}, ["abc", "b"], ["ac"]),
            ({"not": {"const": True}}, [1, False], [True]),
            ({"$defs": {"n": {"const": 1}}, "$ref": "#/$defs/n"}, [1.0], [True]),
        ]
        for spec, lawful, malformed in cases:
            schema = DiscoverySchema(spec)
            for accepted, values in ((True, lawful), (False, malformed)):
                for value in values:
                    with self.subTest(spec=spec, value=value):
                        self.assertEqual(schema.accepts(value), accepted)

    def test_helper_rejects_unsupported_or_cyclic_schemas(self):
        for spec in (
            {"allOf": []},
            {"oneOf": [{}, {"unsupported": True}]},
            {"$ref": "https://example.test/schema#/$defs/n"},
            {"$ref": "#/$defs/missing"},
            {"$defs": {"a": {"$ref": "#/$defs/a"}}},
            {"$defs": {"a": {"$ref": "#/$defs/b"}, "b": {"$ref": "#/$defs/a"}}},
        ):
            with self.subTest(spec=spec), self.assertRaises(ValueError):
                DiscoverySchema(spec)


if __name__ == "__main__":
    DEMO_EXE, FIXTURE_EXE, SCHEMA_V1_PATH, SCHEMA_V2_PATH, SCHEMA_V3_PATH, SCHEMA_V4_PATH, SCHEMA_PATH, CATALOG_SCHEMA, CURSOR_SCHEMA, HEAD_SCHEMA, HEAD_ROUTES_SCHEMA, JSON_API_SCHEMA, JSON_API_ROUTES_SCHEMA, PACKAGE_SCHEMA, PROTECTED_SCHEMA, PROTECTED_ROUTES_SCHEMA, NUMERIC_INSPECT_SCHEMA, NUMERIC_ROUTES_SCHEMA, NESTED_INSPECT_SCHEMA, NESTED_ROUTES_SCHEMA, SLUG_INSPECT_SCHEMA, SLUG_ROUTES_SCHEMA, UNIQUE_INSPECT_SCHEMA, CHAIN_INSPECT_SCHEMA, BATCH_INSPECT_SCHEMA, CHAIN_PLAN_INSPECT_SCHEMA, LANGUAGE_INSPECT_SCHEMA, LANGUAGE_ROUTES_SCHEMA, PAGED_JSON_API_INSPECT_SCHEMA, PAGED_JSON_API_ROUTES_SCHEMA, NAMED_QUEUE_INSPECT_SCHEMA, ROUTED_CHAIN_INSPECT_SCHEMA, ROUTED_BATCH_INSPECT_SCHEMA = (Path(arg).resolve() for arg in sys.argv[1:34])
    CAPABILITIES_SCHEMA = Path(sys.argv[34]).resolve()
    OUTBOUND_INSPECT_SCHEMA, OUTBOUND_STATUS_SCHEMA, PROCESS_STATUS_SCHEMA = (
        Path(arg).resolve() for arg in sys.argv[35:38])
    PROCESS_INSPECT_SCHEMA = Path(sys.argv[38]).resolve()
    unittest.main(argv=[sys.argv[0], *sys.argv[39:]], verbosity=2)
