"""An installed-style executable serves reviewed schema documents in an empty workdir."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from discovery_schema import DiscoverySchema

exe = Path(sys.argv[1]).resolve()
documents = {p.name.removesuffix(".schema.json"): json.loads(p.read_text())
             for p in map(Path, sys.argv[2:])}
# Published documents are frozen. Adding audit_unavailable to these closed
# error enums published new versions (notes v2, queue submission/prune/retry
# v2, events v2, queue work v3); the earlier bytes stay as published. Audit
# store v2 (agent-dev-03) published notes v3 (grant_unavailable,
# grant_mismatch), audit v3 (audit:upgrade, pins, grant codes), db-* v3 and
# ops-status v2 (the read gate's audit_unavailable and grant_unavailable).
FROZEN = {
    "notes-output-v1": "04b6dbc9a19eeb77f3443ded7e52b354a6857849b19d28681aa42f0539c1b5f6",
    "queue-submission-output-v1": "b455dea05a52920557dfc2aeb66095bdc71a6260d4ee7e2228352a6277e22568",
    "queue-prune-output-v1": "90eba93a3c512a80b4cb2dc60172be084387a10d0a496814a4f7300ad139e22e",
    "queue-retry-output-v1": "bb09528ef9884f38636bc3b631b7d51eb98f62d3ffe5f8d69b4bfc0d1e41ded2",
    "event-output-v1": "16b2d8ada58f4e9046238f654501d0b1ef319e930c16ce0f2e3eca654127810b",
    "queue-work-output-v2": "3294f65a89bcf5e23c045059dddcc6d69bb325abd9bcadce64e59b7fbc83c8d7",
    "audit-output-v1": "052b0fb52316b94a65f2abcbf7c1f46609f528621acbd735448eb0258cd65e30",
    "notes-output-v2": "9264d95d80149348f9cbd605f84d87ecda2cac98c458b84d68a0e988d12d9d5d",
    "audit-output-v2": "c92643942f1745698d79080ad43a0a0002b2115a87e2dd9971b0e3777706860e",
    "db-show-v2": "41892f234db285cd87aee4f7b422e539c0b58a0685f171001567d314bee5bfe9",
    "db-table-v2": "783a3008f5b1782fd5faae48234d69dfe3f1ff6cb80f04fdd85302f0276838d8",
    "db-columns-v2": "0d59ae34af56bd32df9134704e24436eb1dd4fe54ac763baadda79b5e7a9d9a8",
    "db-indexes-v2": "7a9fb539f6e8a5b8786b964075e7146d35346d9e7dc64b881c6e2cb8fab6db36",
    "db-has-index-v2": "228cccf201ddc295ebee999b55931ca0f74eabd0338469ee964dac304efc75b1",
    "ops-status-output-v1": "ace60b45c605b8ec6128ae39471ed1604e04f8f46605ddff2e97c604eaeddda3",
    # Published with audit store v2; superseded by agent-dev-03 Task 5.
    "audit-output-v3": "5a41e1d366f682a19fa2191a8d727edef0643d0abb62c739a64d160ee4ff3c35",
    "notes-output-v3": "3959e20e249e23609c4cb704692749130bebbb9fc297924531614889946c1b7b",
    "db-show-v3": "6843a4ecb4ce0af01cb0438506171dc19db01b0da84f0f37603ee653286305bf",
    "db-table-v3": "8b4a1644bfd6626217b57dd53b9061516d8658db03371758f827bfcb960cda58",
    "db-columns-v3": "494b14e5c9e4bfbbe5d1ed58c8ade912bcb21efb1a4d4a2bd8771f703bcdce09",
    "db-indexes-v3": "c49457fc8b529703de4c759368c89f66bcf5a7b13ff26bca8108d53f26487269",
    "db-has-index-v3": "f0ff67b6672b56fc92a47da2aa258ea4e314b91d2bbc79fb16545a619ac2f1f6",
    "ops-status-output-v2": "3d61f5c25949def37ac4d7f2316087b83508334fc90e62dbca71612bfd29c979",
    # Superseded by agent-dev-03 Task 5: a --grant in development or test is
    # grant_invalid before these local-only commands run.
    "event-output-v2": "7858421aff5c7fe715d5e25e5091cc9fd2e98a86e24515c7f29def345d3acfd8",
    "queue-submission-output-v2": "ebcb0ad3e8b7cb50066335b43677b9006f870929dbe1ace3e4427e4ca091be55",
    "queue-prune-output-v2": "58f1dc1c697b84fa34b4144c64e5cc0efb3505e19976a803c6c3393ba48d87a2",
    "queue-retry-output-v2": "4fc224320a716b958664d2fe8866c8d749d83ae50db6ba61bd5892d6c9122d56",
    "queue-work-output-v3": "794c9939d4bc9af2dfc4198dec6b6501fad80565a0dd4db2a5d45e9db9902a6a",
    "queue-failed-output-v1": "bacf30a5d73d2e78be69abd8004a99f8738688559b5a7ad6d966a8c67c6fe40b",
    # Superseded by outbound-01 Task 9: external commands and their endpoints
    # (capabilities v2, inspect v29).
    "capabilities-output-v1": "793e73edcada1c05eb9f511410e02848669d0667a9abf19714ff5a79cefbc337",
    "inspect-output-v28": "2a5985a46fb8ae538af1a00171a27809806b558c7e476a7ced5ed5a2540b34c2",
    # Superseded by outbound-02 Task 6: commands with declared programs
    # (capabilities v3).
    "capabilities-output-v2": "0c6a7d5b9cb2f09f9afb1aa77ae3aa840bf05a4468d13b5f90d646c023a484d3",
    # Every earlier inspect and routes document (outbound-01 E13).
    "inspect-output-v1": "395c2457fca149a2c7241b60af0a4be16a0c4fc59a0246c86e58fe115f699e22",
    "inspect-output-v2": "9861f8d6605cc52701f297972e0f0ee85bb39dfe748244533b794f298579e9d0",
    "inspect-output-v3": "ca7eae5d6a2ee45d253381050d68b02b54689e339e6bd55ca790b6818c8bad41",
    "inspect-output-v4": "7733f6ca0f262867492f23767c5628f5dce90166462adc2b30bd28524b71f559",
    "inspect-output-v5": "80da0f5da19f2d27ea4c41c4c677d1c8de3f7dc56f72980efbdcb8233d7661a2",
    "inspect-output-v6": "7c5b63d94012d90ee75387b5d2f70f681bdd0863274f1d1c9b2d66778b3bb2ad",
    "inspect-output-v7": "79291fcb34cc53bf31659586ef640423b624dc9c82c75f49cc80a81b4b892ad5",
    "inspect-output-v8": "21b5c01cf0ff09c1a78329249fd5c42a54af2011b3613189ec34bb81ad188897",
    "inspect-output-v9": "4db4fc83d5a305b1edd030373c6dfae0701ea9338995a52b0090f41191dc5a08",
    "inspect-output-v10": "7f706c81ff16656b4c9c496a3a0abcd1ba2df42143e383841dee0697a7f3327e",
    "inspect-output-v11": "fb79d55f9843672ee6b6ca8b9d79dc58b2ab8fa850da221d69485e097301525b",
    "inspect-output-v12": "9706c79e7f2577718e4d14775b4c9d976e6b5abac305649394aac045426291f6",
    "inspect-output-v13": "f9f5dcf5721b7a9f9719328a942f3df95b327e0c2df7297234e522229e3d4f5c",
    "inspect-output-v14": "cc0362516f8001c4e003aff8c9d24eb054f34bae05cce317cae436fffdfec354",
    "inspect-output-v15": "40b4f9523092cbda2346b644764a332725215356c9ac9814d386bf6bdb85b861",
    "inspect-output-v16": "0429c4c87775f5d5a39352210be5e24680ef0497bb0f5f2cbd861c3cc42d2412",
    "inspect-output-v17": "7898ff9081cc2547af4e04a306fe86fab100ecec8b2080b2da37cc57cd16a4b9",
    "inspect-output-v18": "99c674456eed0ffa1ea2d037dc296054c99f4d915f95dc677d0b65fc238c131a",
    "inspect-output-v19": "acf84f5eb1bcfde0cdb11dc7f8d97d7e4ff51e331baa74a48ac08dce7757ebdb",
    "inspect-output-v20": "c0240a5c74c854e4105e4a99623783a0a95b9a78033e2e4e35e904d215ebc93b",
    "inspect-output-v21": "93cddc59a9ef9db80356025e5c62b95eabced808af10b024d865e7ef83ebfb4d",
    "inspect-output-v22": "a8a9c117f07df83f327b9e032ebcfa520d8a3e34cde4da947758ceaefef5abaa",
    "inspect-output-v23": "8a3c8ed18d65198ba7abd40e544334c1915329443729c6f87bced5cb27f363d1",
    "inspect-output-v24": "7f5162f9c4427ba655324feb53266ef2f514ce8e52c6ef6d89d1eaa76a2cf42a",
    "inspect-output-v25": "acf24655f4f6e4f0997dce19679b95193a5ce59caeca78e70f536d0050770fe0",
    "inspect-output-v26": "639d52d362cc56fb1d0bdfc5960baaeb4b1efbbb234c76eaae1a80e2ba8fe002",
    "inspect-output-v27": "37cab088a7a7eefc81a992699bd6b4adc7856c044e20d67e2856ad21086028be",
    "inspect-output-v29": "e76b0f507f1bff059dc863ef4186cff0b9a98b9bfca91888dfb2b20d3ea6dca8",
    "routes-output-v5": "4d7e9a1403873020c6e65f7d594c53eb0f0fbe7a7f39d59665d2d4b370a653aa",
    "routes-output-v6": "8d2de86f9d0dc193ef792db214993a2808b30e8b6ee1c92db733712f370e1ba3",
    "routes-output-v7": "14372adb9398b731f83b3d05b5eec1e34d7af6f89bba3b68cbe5ffabd0694c09",
    "routes-output-v8": "ee7376a5c20cbf1d024d2893a839b96298d46ffdf7c087c7e7568c7e2d4407ef",
    "routes-output-v9": "801e81fdf45390c11381620fdf976987b20663773aec7368c2f11ceae31de0fa",
    "routes-output-v10": "36d57a2ee4221f1852f9a5b3b659952c35b7835e3f00be0243956f3c5e27f6fa",
    "routes-output-v11": "87fde2641e01dea3bf2dd838cd00d37ef6b4cd1cfea961c42bf7c20cbfd59784",
    "routes-output-v12": "f3b0ae7a2752f7d726d56bc747d8833926d73e7ef8a40eb11cc8935e7982bf61",
    "routes-output-v13": "91a431c5cf136e68bb71a7cb34519bf23f3710e1c24f865aa70231d8f9829ed9",
    "routes-output-v14": "2c12fa4ad2775a142f75b1af2c44738306aed6d2bbb2b85203dc892d6b861de6",
}
paths = {p.name.removesuffix(".schema.json"): p for p in map(Path, sys.argv[2:])}
for name, digest in FROZEN.items():
    assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == digest, f"published contract {name} changed"
# Every inspect and routes document except the newest is pinned above.
for family in ("inspect-output-v", "routes-output-v"):
    versions = sorted(int(name.removeprefix(family)) for name in documents if name.startswith(family))
    unpinned = [version for version in versions[:-1] if f"{family}{version}" not in FROZEN]
    assert versions and not unpinned, f"superseded {family} documents without a digest: {unpinned}"
env = dict(os.environ, FRAMEWORK_ENV="unusable", FRAMEWORK_DATABASE_URL="unusable")
with tempfile.TemporaryDirectory() as work:
    def invoke(*args, expected=0):
        proc = subprocess.run([exe, "schema", *args, "--json"], cwd=work, env=env,
                              capture_output=True, text=True, timeout=5)
        assert proc.returncode == expected, (proc.stdout, proc.stderr)
        assert not proc.stderr and proc.stdout.count("\n") == 1
        return json.loads(proc.stdout)

    listing = invoke()
    contract = DiscoverySchema(documents["schema-output-v1"])
    assert contract.accepts(listing)
    assert listing["data"]["contracts"] == sorted(documents)
    for name, document in documents.items():
        reply = invoke(name)
        assert contract.accepts(reply)
        assert reply["data"] == {"contract": name, "document": document}
    for unknown in ("db:show", "../README.md", "to-be-reviewed"):
        error = invoke(unknown, expected=2)
        assert contract.accepts(error) and error["error"]["code"] == "unknown_contract"
        assert unknown not in json.dumps(error)
    def read_report(operation, *options):
        proc = subprocess.run([exe, operation, *options, "--json"], cwd=work, env=env,
                              capture_output=True, text=True, timeout=5, check=True)
        assert not proc.stderr
        return json.loads(proc.stdout)

    notes = DiscoverySchema(documents["notes-output-v1"])
    find = {"schema_version":1, "operation":"notes:find", "ok":True, "data":None}
    assert notes.accepts(find)
    row = {"id":"42", "body":"A reviewed note"}
    assert notes.accepts(dict(find, data=row))
    for bad in (dict(find, operation="notes:create"), dict(find, data={"changed":False}),
                dict(find, data=dict(row, owner_id="42")), dict(find, data=dict(row, id=42)),
                dict(find, operation="notes:list", data=[row] * 51),
                dict(find, error={"code":"database_error", "message":"Unexpected"})):
        assert not notes.accepts(bad)

    for operation in ("inspect", "routes"):
        for options in ((), ("--recent-password",)):
            report = read_report(operation, *options)
            name = f"{operation}-output-v{report['data']['manifest_version']}"
            assert invoke("--operation", operation, *options) == invoke(name)
            assert DiscoverySchema(documents[name]).accepts(report)
    submission = DiscoverySchema(documents["queue-submission-output-v1"])
    absent = {"schema_version": 1, "operation": "queue:status", "ok": True,
              "data": {"status": "not_observed"}}
    assert submission.accepts(absent)
    assert not submission.accepts(dict(absent, operation="queue:submit"))
    assert not submission.accepts(dict(absent, data={"status": "committed_pruned", "phase": "waiting",
                                                    "receipt_present": False}))
    uncertain = {"schema_version": 1, "operation": "queue:submit", "ok": False,
                 "error": {"code": "commit_unknown", "message": "Commit outcome unknown. Inspect status before further action."}}
    assert submission.accepts(uncertain)
    assert not submission.accepts(dict(uncertain, operation="queue:status"))
    assert not submission.accepts(dict(uncertain, error=dict(uncertain["error"], message="retry")))
    pruning = DiscoverySchema(documents["queue-prune-output-v1"])
    assert not pruning.accepts(dict(absent, operation="queue:prune", data={"pruned": 33, "stop": "limit"}))
    # Version 2 of the worker summary adds contained handler failures. Version 1
    # still describes older binaries and rejects the new members.
    worker_v1 = DiscoverySchema(documents["queue-work-output-v1"])
    worker_v2 = DiscoverySchema(documents["queue-work-output-v2"])
    older = {"schema_version": 1, "operation": "queue:work", "ok": True,
             "data": {"selected": 8, "succeeded": 0, "rejected": 0, "released": 0, "terminalized": 0,
                      "lost": 0, "unknown": 0, "errors": 0, "stop": "job_limit"}}
    contained = dict(older, data=dict(older["data"], failed=8, stop="handler_failures"))
    assert worker_v1.accepts(older) and not worker_v2.accepts(older)
    assert worker_v2.accepts(contained) and not worker_v1.accepts(contained)
    assert worker_v2.accepts(dict(older, data=dict(older["data"], failed=0)))
    assert not worker_v2.accepts(dict(contained, data=dict(contained["data"], failed=-1)))
    assert not worker_v2.accepts(dict(contained, data=dict(contained["data"], failed="8")))
    # Only the new versions admit audit_unavailable; the frozen ones reject it.
    refused = {"code": "audit_unavailable", "message": "Operator audit unavailable; the command was not run"}
    for operation, old, new in [("notes:create", "notes-output-v1", "notes-output-v2"),
                                ("queue:submit", "queue-submission-output-v1", "queue-submission-output-v2"),
                                ("queue:prune", "queue-prune-output-v1", "queue-prune-output-v2"),
                                ("queue:retry", "queue-retry-output-v1", "queue-retry-output-v2"),
                                ("event:publish", "event-output-v1", "event-output-v2"),
                                ("queue:work", "queue-work-output-v2", "queue-work-output-v3")]:
        reply = {"schema_version": 1, "operation": operation, "ok": False, "error": refused}
        assert DiscoverySchema(documents[new]).accepts(reply), new
        assert not DiscoverySchema(documents[old]).accepts(reply), old
        newest = {"notes:create": "notes-output-v4", "queue:submit": "queue-submission-output-v3",
                  "queue:prune": "queue-prune-output-v3", "queue:retry": "queue-retry-output-v3",
                  "event:publish": "event-output-v3", "queue:work": "queue-work-output-v4"}[operation]
        assert invoke("--operation", operation) == invoke(newest)
    # Version 2 of the audit contract adds the missing install entry and the
    # resumed installation; version 1 rejects both.
    missing = {"schema_version": 1, "operation": "audit:verify", "ok": False,
               "error": {"code": "audit_install_missing", "message": "Audit position 1 is not the install entry"}}
    resumed = {"schema_version": 1, "operation": "audit:install", "ok": True,
               "data": {"status": "resumed", "key_pin": "0" * 96, "head": {"position": 1, "capacity": 4096},
                        "migrations": [{"version": "20261207010000", "name": "create_operator_audit",
                                        "checksum": "0" * 64}]}}
    for reply in (missing, resumed):
        assert DiscoverySchema(documents["audit-output-v2"]).accepts(reply), reply
        assert not DiscoverySchema(documents["audit-output-v1"]).accepts(reply), reply
    # Version 3 adds audit:upgrade, both pins and the installation, and the
    # grant codes; version 2 rejects them. Notes v3 adds the two refusals of
    # an audit store that does not admit the invocation.
    installed = {"schema_version": 1, "operation": "audit:install", "ok": True,
                 "data": dict(resumed["data"], status="installed", operator_key_pin="1" * 96,
                              installation="2" * 32, environment="production")}
    upgraded = {"schema_version": 1, "operation": "audit:upgrade", "ok": True,
                "data": {"status": "upgraded", "operator_key_pin": "1" * 96, "installation": "2" * 32,
                         "migrations": resumed["data"]["migrations"], "head": {"position": 2, "capacity": 4096}}}
    verified = {"schema_version": 1, "operation": "audit:verify", "ok": True,
                "data": {"verified": 2, "head": {"position": 2, "capacity": 4096}, "installation": "2" * 32}}
    reused = {"schema_version": 1, "operation": "audit:install", "ok": False,
              "error": {"code": "operator_key_reused", "message": "The operator key must differ from the audit key"}}
    for reply in (installed, upgraded, verified, reused):
        assert DiscoverySchema(documents["audit-output-v3"]).accepts(reply), reply
        assert not DiscoverySchema(documents["audit-output-v2"]).accepts(reply), reply
    resumed_upgrade = dict(upgraded, data=dict(upgraded["data"], status="resumed"))
    for code, message in (("audit_store_unsupported",
                           "The audit store's pending migrations are not the ones this upgrade applies"),
                          ("audit_installation_mismatch",
                           "The audit head installation differs from its installation entry")):
        reply = {"schema_version": 1, "operation": "audit:upgrade", "ok": False,
                 "error": {"code": code, "message": message}}
        assert DiscoverySchema(documents["audit-output-v3"]).accepts(reply), reply
    assert DiscoverySchema(documents["audit-output-v3"]).accepts(resumed_upgrade)
    # Version 4 adds audit:verify's grant use cross-check; version 3 rejects it.
    use_mismatch = {"schema_version": 1, "operation": "audit:verify", "ok": False,
                    "error": {"code": "audit_grant_use_mismatch",
                              "message": "Audit grant uses do not match their entries"}}
    assert DiscoverySchema(documents["audit-output-v4"]).accepts(use_mismatch)
    assert not DiscoverySchema(documents["audit-output-v3"]).accepts(use_mismatch)
    for reply in (installed, upgraded, verified, reused, resumed_upgrade):
        assert DiscoverySchema(documents["audit-output-v4"]).accepts(reply), reply
    # audit:upgrade re-applying the grants of a current store reports
    # repaired, which version 4 accepts and the published version 3 rejects.
    repaired = dict(upgraded, data=dict(upgraded["data"], status="repaired"))
    assert DiscoverySchema(documents["audit-output-v4"]).accepts(repaired)
    assert not DiscoverySchema(documents["audit-output-v3"]).accepts(repaired)
    # The read gate's refusals: db-* v3 and ops-status v2 accept them, the
    # earlier versions do not.
    for refusal, message in (("audit_unavailable", "Operator audit unavailable; the command was not run"),
                             ("grant_unavailable", "Operator grants unavailable; the command was not run")):
        for operation, name in (("db:show", "db-show"), ("db:table", "db-table"), ("db:columns", "db-columns"),
                                ("db:indexes", "db-indexes"), ("db:has-index", "db-has-index"),
                                ("ops:status", "ops-status-output")):
            reply = {"schema_version": 1, "operation": operation, "ok": False,
                     "error": {"code": refusal, "message": message}}
            new, old_version = (("v2", "v1") if operation == "ops:status" else ("v3", "v2"))
            assert DiscoverySchema(documents[f"{name}-{new}"]).accepts(reply), (name, reply)
            assert not DiscoverySchema(documents[f"{name}-{old_version}"]).accepts(reply), (name, reply)
    for code in ("grant_unavailable", "grant_mismatch"):
        reply = {"schema_version": 1, "operation": "notes:create", "ok": False,
                 "error": {"code": code, "message": "Operator grants unavailable; the command was not run"}}
        assert DiscoverySchema(documents["notes-output-v3"]).accepts(reply), reply
        assert not DiscoverySchema(documents["notes-output-v2"]).accepts(reply), reply
    # The demo's production gate (agent-dev-03 Task 5): notes v4, db-* v4 and
    # ops-status v3 add the grant codes; the local-only queue and event
    # contracts add grant_invalid for a grant outside production. The earlier
    # versions reject them.
    grant_codes = [("grant_required", "This production command requires an operator grant"),
                   ("grant_invalid", "The grant is not a valid operator grant"),
                   ("grant_invalid", "Grants apply only in production"),
                   ("grant_mismatch", "The grant does not match this invocation"),
                   ("grant_expired", "The grant is outside its validity window"),
                   ("grant_exhausted", "The grant has no remaining use"),
                   ("grant_unavailable", "Operator grants unavailable; the command was not run"),
                   ("audit_unavailable", "Operator audit unavailable; the command was not run")]
    previous_grant_codes = {"grant_unavailable", "audit_unavailable"}
    for operation, new, old in [("notes:list", "notes-output-v4", "notes-output-v3"),
                                ("ops:status", "ops-status-output-v3", "ops-status-output-v2"),
                                *[(f"db:{n}", f"db-{n}-v4", f"db-{n}-v3")
                                  for n in ("show", "table", "columns", "indexes", "has-index")]]:
        for code, message in grant_codes:
            reply = {"schema_version": 1, "operation": operation, "ok": False,
                     "error": {"code": code, "message": message}}
            assert DiscoverySchema(documents[new]).accepts(reply), (new, code, message)
            known = code in previous_grant_codes or (operation == "notes:list" and code == "grant_mismatch")
            assert DiscoverySchema(documents[old]).accepts(reply) == known, (old, code, message)
            if new.startswith("db-"):  # notes and ops-status pair codes with any message
                assert not DiscoverySchema(documents[new]).accepts(
                    dict(reply, error={"code": code, "message": "unreviewed"})), (new, code)
    # The granted registry refuses an invalid FRAMEWORK_ENV for every gated
    # read before any gate or body (Task 5 fix round 1): ops-status v3 and
    # db-* v4 accept its envelope, the earlier versions do not.
    registry_environment = {"code": "invalid_environment", "message": "Invalid framework environment"}
    for operation, new, old in [("ops:status", "ops-status-output-v3", "ops-status-output-v2"),
                                *[(f"db:{n}", f"db-{n}-v4", f"db-{n}-v3")
                                  for n in ("show", "table", "columns", "indexes", "has-index")]]:
        reply = {"schema_version": 1, "operation": operation, "ok": False, "error": registry_environment}
        assert DiscoverySchema(documents[new]).accepts(reply), new
        assert not DiscoverySchema(documents[old]).accepts(reply), old
    outside = {"code": "grant_invalid", "message": "Grants apply only in production"}
    for operation, new, old in [("event:publish", "event-output-v3", "event-output-v2"),
                                ("queue:submit", "queue-submission-output-v3", "queue-submission-output-v2"),
                                ("queue:work", "queue-work-output-v4", "queue-work-output-v3"),
                                ("queue:prune", "queue-prune-output-v3", "queue-prune-output-v2"),
                                ("queue:retry", "queue-retry-output-v3", "queue-retry-output-v2"),
                                ("queue:failed", "queue-failed-output-v2", "queue-failed-output-v1")]:
        reply = {"schema_version": 1, "operation": operation, "ok": False, "error": outside}
        assert DiscoverySchema(documents[new]).accepts(reply), new
        assert not DiscoverySchema(documents[old]).accepts(reply), old
        for code, message in grant_codes:
            if code not in ("grant_invalid", "audit_unavailable"):  # no other grant code is published
                assert not DiscoverySchema(documents[new]).accepts(
                    dict(reply, error={"code": code, "message": message})), (new, code, message)
    for operation, name in {
        "event:publish": "event-output-v3", "event:status": "event-output-v3",
        "queue:submit": "queue-submission-output-v3", "queue:status": "queue-submission-output-v3",
        "queue:work": "queue-work-output-v4", "queue:prune": "queue-prune-output-v3",
        "queue:retry": "queue-retry-output-v3", "queue:forget-retry": "queue-retry-output-v3",
        "queue:failed": "queue-failed-output-v2",
        "audit:install": "audit-output-v4", "audit:verify": "audit-output-v4", "audit:key-init": "audit-output-v4",
        "audit:upgrade": "audit-output-v4", "ops:status": "ops-status-output-v3",
        "docs": "docs-output-v1", "verify": "verify-output-v1",
        "migrate:snapshots": "migrate-snapshots-v1", "schema": "schema-output-v1",
        "db:show": "db-show-v4", "db:table": "db-table-v4", "db:columns": "db-columns-v4",
        "db:indexes": "db-indexes-v4", "db:has-index": "db-has-index-v4",
        "make:migration:preview": "make-migration-output-v2",
        "migrate:index-plans": "migrate-index-output-v1", "notes:create": "notes-output-v4",
    }.items():
        assert invoke("--operation", operation) == invoke(name)
    for operation in ("", "Inspect", "../README.md", "queue", "db", "serve", "notes:add", "framework-pq-deploy-probe"):
        error = invoke("--operation", operation, expected=2)
        assert contract.accepts(error) and error["error"]["code"] == "unknown_contract"
        if operation:
            assert operation not in json.dumps(error)

    for options in (("cli-output-v1", "--operation", "inspect"),
                    ("--operation", "inspect", "--operation", "routes"),
                    ("--recent-password",),
                    ("--operation", "docs", "--recent-password")):
        proc = subprocess.run([exe, "schema", *options, "--json"], cwd=work, env=env,
                              capture_output=True, text=True, timeout=5)
        assert proc.returncode == 124 and not proc.stdout and proc.stderr, proc
    assert not list(Path(work).iterdir())
print(f"Offline executable served {len(documents)} reviewed output schemas exactly.")
