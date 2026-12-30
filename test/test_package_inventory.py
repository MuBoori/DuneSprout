"""Check compiled package declarations against the real application and policy artifacts."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


# OCaml emits initialized compilation-unit entry symbols. Mach-O adds an
# underscore. Use defined global symbols from the actual linked executables.
ENTRY = re.compile(r"(?:^|\s)_?caml([A-Za-z0-9_]+?)(?:\$entry|__entry|\.entry)$")
linked = {
    "framework-audit": {"Framework_audit", "Framework_audit_postgres", "Framework_audit_command"},
    "framework-auth": {"Account_service", "Account_bootstrap"},
    "framework-console-eio": {"Framework_console_eio"},
    "framework-core": {"Framework_core__Safe_url", "Framework_core__Validation", "Framework_custody"},
    "framework-crypto": {"Framework_crypto", "Framework_crypto_bootstrap"},
    "framework-db": {"Framework_db__Postgres", "Framework_db__Query", "Framework_pg_driver"},
    "framework-events": {"Event_bootstrap", "Event_plan"},
    "framework-http": {"Framework_http__Http", "Framework_http_bootstrap"},
    "framework-migrate": {"Framework_migrate__Migration", "Framework_migrate__Migrator"},
    "framework-notifications": {"Framework_notifications", "Notice_browser"},
    "framework-outbound": {"Framework_outbound", "Framework_outbound_startup", "Framework_outbound_bootstrap",
                           "Framework_outbound_grant"},
    "framework-process": {"Framework_process", "Framework_process_internal__Program", "Framework_process_startup",
                          "Framework_process_bootstrap", "Framework_process_grant"},
    "framework-queue": {"Queue_declaration", "Queue_worker"},
    "framework-view": {"Framework_view__View", "Framework_view__Asset_manifest"},
}
application = {"Dune__exe__Main", "Demo_data__App_migrations", "Demo_cli__Developer_cli", "Demo_cli__Discovery"}
policy = {"Framework_policy__Policy"}
optional = {"Framework_scripted", "Framework_outbound_testing", "Framework_outbound_fake", "Framework_process_testing", "Framework_process_fake",
            "Flag_discovery", "Flag_engine", "Flag_postgres", "Flag_memory",
            "Framework_db_vector", "Framework_db_pq_operator", "Fixture_demo", "Versioned_notes",
            "Account_registration", "Account_registration_service", "Account_registration_browser",
            "Account_recovery", "Account_recovery_delivery", "Account_recovery_browser", "Framework_cache_scoped",
            "Framework_cache", "Framework_cache__Cache_postgres", "Framework_mail", "Mail_capability", "Mail_bootstrap", "Mail_testing",
            "Framework_storage", "Framework_storage_internal", "Framework_storage_bootstrap", "Framework_storage_delete",
            "Framework_storage_handlers",
            "Framework_test_http", "Framework_test_console", "Framework_test_wire", "Framework_test_log"}


def units(path):
    listing = subprocess.check_output(["nm", "-g", path], text=True, timeout=10)
    return {match.group(1) for line in listing.splitlines()
            if not re.search(r"\sU\s", line)
            if (match := ENTRY.search(line))}


def run():
    demo, checker, requirements = (Path(value).resolve() for value in sys.argv[1:])
    environment = {k:v for k,v in os.environ.items() if not k.startswith(("FRAMEWORK_", "CAQTI_", "PG"))}
    environment["FRAMEWORK_DATABASE_URL"] = "invalid_fixture_value"
    with tempfile.TemporaryDirectory(prefix="fw-package-inventory-") as directory:
        output = subprocess.check_output([demo, "inspect", "--json"], cwd=directory,
                                         env=environment, text=True, timeout=6)
        manifest = json.loads(output)["data"]
        assert not list(Path(directory).iterdir())
    packages = manifest["packages"]
    names = [pkg["name"] for pkg in packages]
    assert names == sorted(set(names))
    requirement_names = set(re.findall(r'"(framework-[a-z-]+)"', requirements.read_text()))
    assert set(names) == requirement_names | {"framework-kit"}
    roles = {pkg["name"]:pkg["linkage"] for pkg in packages}
    assert roles == {**dict.fromkeys(linked, "runtime"), "framework-kit":"application",
                     "framework-policy":"build_tool"}
    assert all(pkg["capabilities"] == sorted(set(pkg["capabilities"])) and pkg["capabilities"] for pkg in packages)
    runtime_units = units(demo)
    for package, anchors in linked.items():
        assert anchors <= runtime_units, (package, anchors - runtime_units)
    assert application <= runtime_units, application - runtime_units
    assert not (policy | optional) & runtime_units
    assert policy <= units(checker)
    print("Compiled inventory matches the default app runtime linkage, package requirements, and separate policy tool.")


if __name__ == "__main__":
    run()
