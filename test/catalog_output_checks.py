"""Check the operation-selected contract with real CLI responses in an owned database."""

from pathlib import Path
import tempfile
from urllib.parse import urlencode

from discovery_schema import DiscoverySchema


def qualify_catalog_output(invoke, env, *, table, index, admin_uri, newest="v3"):
    calls = {
        "db:show": (),
        "db:table": (table,),
        "db:columns": (table,),
        "db:indexes": (table,),
        "db:has-index": (table, index),
    }
    invalid_arguments = {
        "db:show": (("--after", "untrusted.table"), "invalid_table"),
        "db:table": (("untrusted.table",), "invalid_table"),
        "db:columns": ((table, "--after", "尾" * 22), "invalid_column_cursor"),
        "db:indexes": ((table, "--after", "尾" * 22), "invalid_index_cursor"),
        "db:has-index": ((table, "untrusted.index"), "invalid_index"),
    }
    setting = "FRAMEWORK_DATABASE_URL"
    missing = dict(env)
    missing.pop(setting, None)
    invalid = dict(env, FRAMEWORK_DATABASE_URL="untrusted-config-sentinel")
    invalid_environment = dict(invalid, FRAMEWORK_ENV="untrusted-environment-sentinel")
    unsafe = dict(env, FRAMEWORK_DATABASE_URL=admin_uri)
    with tempfile.TemporaryDirectory(prefix="fw-missing-socket-") as directory:
        endpoint = "postgresql:///?" + urlencode({"host": str(Path(directory).resolve()),
                                                  "dbname": "framework_test", "user": "framework_app"})
        unavailable = dict(env, FRAMEWORK_DATABASE_URL=endpoint)
        for operation, args in calls.items():
            base = operation.replace(":", "-")
            selected = invoke(("schema", "--operation", operation), invalid, 0)
            assert selected["data"]["contract"] == f"{base}-{newest}", selected["data"]["contract"]
            legacy = invoke(("schema", base + "-v1"), invalid, 0)
            old = DiscoverySchema(legacy["data"]["document"])
            current = DiscoverySchema(selected["data"]["document"])
            success = invoke((operation, *args), env, 0)
            assert old.accepts(success) and current.accepts(success)
            bad_args, bad_code = invalid_arguments[operation]
            cases = [(args, missing, 2, "missing_configuration"),
                     (args, invalid, 2, "invalid_configuration"),
                     (args, invalid_environment, 2, "invalid_environment"),
                     (args, unsafe, 4, "unsafe_database_role"),
                     (args, unavailable, 4, "database_error"),
                     (bad_args, invalid, 2, bad_code)]
            if operation == "db:table":
                cases.append((("schema_v2_absent",), env, 4, "not_found"))
            for arguments, settings, status, error_code in cases:
                refusal = invoke((operation, *arguments), settings, status)
                error = refusal["error"]
                assert error["code"] == error_code
                assert current.accepts(refusal) and not old.accepts(refusal), (operation, error_code)
                assert "untrusted-" not in error["message"] and directory not in error["message"]
                assert not current.accepts(dict(refusal, data=success["data"]))
                assert not current.accepts(dict(refusal, ok=True))
                assert not current.accepts(dict(refusal, error=dict(error, message="unreviewed")))
                assert not current.accepts(dict(refusal, error=dict(error, code="unreviewed")))
                assert not current.accepts(dict(refusal, error=dict(error, extra="unreviewed")))
                assert not current.accepts(dict(refusal, operation="docs"))
                assert not current.accepts(dict(success, error=error))
                mismatched = {"code":"not_found", "message":"Database row not found"}
                if operation != "db:table":
                    assert not current.accepts(dict(refusal, error=mismatched))
            # Both fields appear in reviewed diagnostics, but this pairing does not.
            assert not current.accepts(dict(refusal, error={
                "code":"database_timeout", "message":"Database operation failed"}))
