"""Stage Auth independently of Kit and qualify its installed compiler boundary."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True

from test_http_consumer import PACKAGES, ROOT, check_fixture_absence, copy_project, postgres_environment, run

DEPENDENCIES = [*PACKAGES, "framework-db", "framework-crypto"]
OWNERS = {"model": "Account_model", "credentials": "Account_credentials", "admission": "Admission",
          "service": "Account_service", "browser": "Account_browser", "bootstrap": "Account_bootstrap",
          "recovery": "Account_recovery", "registration": "Account_registration"}
SERVICE_EXTRA = {"service/account_service__.cmi", "service/.private/account_service__Account_input.cmi",
                 "service/.private/account_service__Session_repository.cmi"}
BROWSER_EXTRA = {"browser/account_browser__.cmi", "browser/.private/account_browser__Account_bridge.cmi"}
PRELUDE = """let ready = Framework_http.Http.text "ready"
module J = Framework_core.Structured_json
let check_request () =
  let page = J.tagged ~tag:"kind" ["page",J.required "size" (J.int64 ~min:1L ~max:20L)] in
  let request = J.object_ (J.required "query" page) in
  J.decode request {|{"query":{"kind":"page","size":3}}|} = Ok 3L &&
  J.decode request {|{"query":{"kind":"page","size":3,"owner":1}}|} =
    Error {J.path=[J.Field "query";J.Field "owner"];reason=J.Unknown_field} &&
  (match J.decode_detailed request {|{"query":{"kind":"page","size":3,"private-client-key":1}}|} with
   | Error issue -> J.Diagnostic.path issue = [J.Field "query"] &&
       J.Diagnostic.reason issue = J.Unknown_field && J.Diagnostic.pointer issue = "/query"
   | Ok _ -> false)
"""
REVIEWED = """let canonical value =
  Option.map Account_model.Email.to_string (Account_model.Email.of_string value)
let enroll = Account_registration.redeem
let redeem = Account_recovery.redeem
let id = Account_credentials.id
let version = Account_credentials.version
let peer = Admission.peer_of_ipv4
let reserve = Admission.reserve_login
let validate = Admission.validate_pool
let login_form = Account_service.login_form
let home = Account_service.home
let login = Account_service.login
let logout = Account_service.logout
let clear = Account_service.clear_view
let read = Account_credentials.read_candidate
let decode = Account_credentials.decode_candidate
let input = Account_service.Input.login_post
let view = Account_service.issue_view
let routes = Account_browser.routes
let read_json = Account_service.Input.recipient_json
let change_json = Account_service.Input.recipient_json_change
let post_reader = Account_service.Recipient.with_post_reader
let protected_form = Account_service.Input.protected_form
let form_feedback = Account_service.Recipient.with_form_feedback
let form_change = Account_service.Recipient.with_form_change
let eager_models = Framework_db.Postgres.Relations.eager
let read_models = Account_service.Shared_tenant.relations
let update_models = Account_service.Shared_tenant.update
let versioned_change = Account_service.Shared_tenant.versioned_change
let with_live = Account_bootstrap.with_live
let reservation = Framework_http_internal.Reply.check_browser_reservation
"""
REVIEWED_INTERFACE = """open Framework_http_internal
module S := Account_service
val enroll : pool:Framework_db.Postgres.pool -> Account_registration.digest ->
  password:Framework_crypto.Password.record -> (bool, Framework_db.Error.t) result
val redeem : pool:Framework_db.Postgres.pool -> Account_recovery.digest ->
  replacement:Framework_crypto.Password.record -> (bool, Framework_db.Error.t) result
val routes : live:Account_browser.live option -> select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result
val with_live : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  (Account_browser.live -> ('a, Account_bootstrap.start_error) result) -> ('a, Account_bootstrap.start_error) result
val validate : Admission.t -> Framework_db.Postgres.pool -> (unit, Framework_db.Error.t) result
val login_form : S.t -> Scope.t -> Reply.reservation -> S.Input.form_get -> (S.result_form, Reply.terminal_denial) result
val login : S.t -> Scope.t -> Reply.reservation -> S.Input.login_post -> (S.committed_issue,Reply.terminal_denial) result
val logout : S.t -> Scope.t -> Reply.reservation -> S.Input.logout_post -> (S.committed_clear,Reply.terminal_denial) result
val clear : Reply.reservation -> S.committed_clear -> Scope.t * Reply.Browser_output.clean_target
val read : Framework_db.Postgres.runtime Framework_db.Postgres.session -> Account_model.Email.t ->
  (Account_credentials.candidate option, Framework_db.Error.t) result
val decode : Account_credentials.candidate -> Account_credentials.snapshot
val home : S.t -> Scope.t -> Reply.reservation -> S.Input.home_get -> (S.approved_form, Reply.terminal_denial) result
val input : Scope.t -> Reply.reservation -> Ingress.browser_input -> (S.Input.login_post, Reply.terminal_denial) result
val read_json : schema:'a Framework_core.Structured_json.t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
  (S.Input.recipient_post_read * 'a, Reply.terminal_denial) result
val change_json : schema:'a Framework_core.Structured_json.t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
  (S.Input.recipient_change * 'a, Reply.terminal_denial) result
val eager_models : Framework_db.Postgres.Relations.access -> ('m,'result) Framework_db.Relation.t ->
  'm Framework_db.Relation.key list -> (('m Framework_db.Relation.key * 'result) list,Framework_db.Error.t) result
val versioned_change : S.Recipient.change S.Recipient.grant -> ('m,'v) S.Shared_tenant.versioned -> tenant:int64 ->
  ('m,'v) Framework_db.Versioned_model.change -> (('m,'v) Framework_db.Versioned_model.event,Framework_db.Error.t) result
val update_models : S.Recipient.change S.Recipient.grant -> ('s,'t,'v) S.Shared_tenant.change_set -> tenant:int64 ->
  source:'s Framework_db.Relation.key -> targets:'t Framework_db.Relation.key list -> expected:'v -> replacement:'v ->
  (Framework_db.Relation.Change.outcome,Framework_db.Error.t) result
val read_models : max_queries:int -> S.Recipient.read S.Recipient.grant -> S.Shared_tenant.relations -> tenant:int64 ->
  (Framework_db.Postgres.Relations.access -> ('a,Framework_db.Error.t) result) -> ('a,Framework_db.Error.t) result
val protected_form : 'a Framework_core.Validation.t -> 'a S.Input.protected_form option
val form_feedback : pool:Framework_db.Postgres.pool -> form:'input S.Input.protected_form ->
  S.t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
  (S.Recipient.read S.Recipient.grant -> ('input, string list) result ->
    ('a, Reply.terminal_denial) result) -> ('a, Reply.terminal_denial) result
val form_change : pool:Framework_db.Postgres.pool -> form:'input S.Input.protected_form ->
  S.t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
  (S.Recipient.change S.Recipient.grant -> 'input ->
    ('a, Reply.terminal_denial) result) -> ('a, Reply.terminal_denial) result
val post_reader : pool:Framework_db.Postgres.pool -> S.t -> Scope.t -> Reply.reservation -> S.Input.recipient_post_read ->
  (S.Recipient.read S.Recipient.grant -> ('a, Reply.terminal_denial) result) -> ('a, Reply.terminal_denial) result
val view : Reply.reservation -> S.committed_issue -> Scope.t * S.delivery * Reply.Browser_output.clean_target * S.session * S.csrf
val reservation : Scope.t -> Reply.reservation -> unit
val canonical : string -> string option
val id : Account_credentials.snapshot -> int64
val version : Account_credentials.snapshot -> Account_credentials.version
val peer : string -> Admission.peer option
val reserve : Admission.t -> peer:Admission.peer -> identifier:Account_model.Email.t ->
  (Admission.decision, Framework_db.Error.t) result
"""


def load_paths(info, kind):
    return set(next(line for line in info.splitlines() if line.startswith(f"  {kind}:")).split()[1:])


def inventory(directory):
    return {str(path.relative_to(directory)): sha256(path.read_bytes()).hexdigest()
            for path in sorted(directory.rglob("*")) if path.is_file()}


def stage_binding(stage, producer, env):
    package = Path(run(["ocamlfind", "query", "postgresql"], producer, env).strip()).resolve()
    metadata = (package / "dune-package").read_text()
    assert "(version 5.4.0+framework1)" in metadata
    assert "(name postgresql.framework-bytecode-abi1)" in metadata
    assert "postgresql.framework-bytecode-abi1" in (stage / "lib/framework-db/dune-package").read_text()
    marker = package / "framework-bytecode-abi1"
    assert marker.is_dir() and not list(marker.rglob("*.cmi")), "unexpected ABI marker compilation unit"
    shutil.copytree(package, stage / "lib/postgresql")
    shutil.copytree(package.parent.parent / "doc/postgresql", stage / "doc/postgresql")
    stub_dir = stage / "lib/stublibs"
    stub_dir.mkdir(exist_ok=True)
    shutil.copyfile(package.parent / "stublibs/dllpostgresql_stubs.so", stub_dir / "dllpostgresql_stubs.so")
    print("staged PostgreSQL 5.4.0+framework1 binding and shared stub, "
          "empty ABI marker and driver's installed marker dependency", flush=True)


def qualify(profile, inventory_path):
    with tempfile.TemporaryDirectory(prefix="fw-auth-consumer-") as temp:
        base = Path(temp).resolve()
        producer, auth, stage, consumer = (base / name for name in ("producer", "auth", "stage", "consumer"))
        copy_project(producer)
        env = dict(os.environ)
        env.pop("DUNE_BUILD_DIR", None)
        env.pop("OCAMLPATH", None)
        postgres_environment(env, ROOT)
        for key, directory in [("FRAMEWORK_OPENSSL_PREFIX", "openssl"), ("FRAMEWORK_ARGON2_PREFIX", "argon2")]:
            local = ROOT / ".postgres" / directory
            if local.is_dir():
                env.setdefault(key, str(local))
        build = ["dune", "build", "--profile", profile]
        run([*build, "bin/policy_main.exe", *(name + ".install" for name in DEPENDENCIES)], producer, env)
        run(["dune", "install", "--profile", profile, "--prefix", stage, *DEPENDENCIES], producer, env)
        stage_binding(stage, producer, env)
        env["OCAMLPATH"] = str(stage / "lib")

        # The Auth producer contains just its own sources and package. Every
        # dependency, including both crypto facades, comes from installation.
        (auth / "lib").mkdir(parents=True)
        shutil.copytree(ROOT / "lib/auth", auth / "lib/auth")
        flash_grants = Path("config/postgresql/account-flash-grants.sql")
        flash_migration = Path("database/migrations/m20261205030000_create_session_flash.ml")
        for asset in (flash_grants, flash_migration):
            (auth / asset.parent).mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / asset, auth / asset)
        for name in ("dune", "dune-project", "framework-auth.opam"):
            shutil.copyfile(ROOT / name, auth / name)
        run([*build, "--only-packages", "framework-auth", "framework-auth.install"], auth, env)
        if profile == "release":
            run(["dune", "build", "-p", "framework-auth", "framework-auth.install"], auth, env)
        auth_build = auth / "_build/default"
        manifest = (auth_build / "framework-auth.install").read_text()
        check_fixture_absence(manifest.splitlines())
        run(["dune", "install", "--profile", profile, "--prefix", stage, "framework-auth"], auth, env)
        flash_share = stage / "share/framework-auth"
        assert (flash_share / flash_grants.name).read_bytes() == (ROOT / flash_grants).read_bytes()
        assert (flash_share / "examples" / flash_migration.name).read_bytes() == (ROOT / flash_migration).read_bytes()
        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)
        assert not (stage / "lib/framework-kit").exists()
        assert not (stage / "bin/framework-demo").exists()
        check_fixture_absence(stage.rglob("*"))
        installed_auth = stage / "lib/framework-auth"
        assert sorted(path.relative_to(installed_auth).as_posix() for path in installed_auth.rglob("*.cmi")) == sorted(
            {f"{name}/{unit.lower()}.cmi" for name, unit in OWNERS.items()} | SERVICE_EXTRA | BROWSER_EXTRA)
        metadata = (stage / "lib/framework-auth/dune-package").read_text()
        print(f"{profile}: installed framework-auth manifest\n{manifest}", flush=True)

        for sublibrary, unit in OWNERS.items():
            location = stage / "lib/framework-auth" / sublibrary
            basename = unit.lower()
            if sublibrary in ("service", "browser"):
                for extra in (SERVICE_EXTRA if sublibrary == "service" else BROWSER_EXTRA):
                    compiled = installed_auth / extra
                    files = [compiled, compiled.with_suffix(".cmt")]
                    if compiled.name == "account_browser__Account_bridge.cmi":
                        files.append(compiled.with_suffix(".cmti"))
                    info = run(["ocamlobjinfo", *files], auth, env)
                    assert f"Unit name: {compiled.stem}".lower() in info.lower()
                    print(info, flush=True)
                assert (location / f"{basename}__.ml").is_file()
            else:
                assert {file.name for file in location.rglob("*.cmi")} == {f"{basename}.cmi"}
            for extension in ("cmt", "cmti", "cmx", "cma", "cmxa", "ml", "mli"):
                assert (location / f"{basename}.{extension}").is_file(), (sublibrary, extension)
            assert f"framework-auth.{sublibrary}" in metadata
            info = run(["ocamlobjinfo", location / f"{basename}.cmi",
                        location / f"{basename}.cmt", location / f"{basename}.cmti"], auth, env)
            assert f"Unit name: {unit}" in info
            print(info, flush=True)
        if inventory_path:
            details = {
                "profile": profile,
                "auth_manifest_sha256": sha256(manifest.encode()).hexdigest(),
                "auth_producer_sources": inventory(auth / "lib/auth"),
                "installed_files": inventory(stage),
            }
            inventory_path.write_text(json.dumps(details, indent=2) + "\n")

        live_consumer = base / "live-consumer"
        shutil.copytree(ROOT / "test/auth_consumer", live_consumer)
        modes = ("main.exe", "main.bc", "main.bc.exe")
        run([*build, *modes], live_consumer, env)
        live_build = live_consumer / "_build/default"
        bytecode = run(["ocamlobjinfo", live_build / "main.bc"], live_consumer, env)
        primitives = [line.strip() for line in bytecode.splitlines() if "PQsendQueryParams_stub" in line]
        assert primitives == ["PQsendQueryParams_stub_bc_framework1"], primitives
        print(f"{profile}: ordinary bytecode references {primitives[0]}", flush=True)
        # Kit's workspace executable is used only by the test harness to
        # migrate the owned database. It is absent from OCAMLPATH and the stage.
        fixture_env = dict(env)
        fixture_env.pop("OCAMLPATH")
        run([*build, "examples/demo/main.exe", "examples/account_flash/main.exe", "test/account_login_setup.exe"], producer, fixture_env)
        producer_build = producer / "_build/default"
        for binary in modes:
            outcome = run([sys.executable, "-B", "test/with_postgres.py", sys.executable, "-B",
                           "test/test_account_wire.py", producer_build / "examples/demo/main.exe",
                           producer_build / "test/account_login_setup.exe", "installed",
                           live_build / binary], producer, env)
            print(f"{profile}: independently staged Auth {binary}\n{outcome}", end="", flush=True)

        for binary in ("main.exe", "main.bc"):
            outcome = run([sys.executable, "-B", "test/with_postgres.py", "--owned-tree",
                           sys.executable, "-B", "test/session_flash/check.py", "installed",
                           producer_build / "examples/account_flash/main.exe", producer_build / "examples/demo/main.exe",
                           producer_build / "test/account_login_setup.exe", flash_share / flash_grants.name,
                           live_build / binary], producer, env)
            print(f"{profile}: independently staged Auth flash {binary}\n{outcome}", end="", flush=True)

        paired = base / "paired-consumer"
        paired.mkdir()
        (paired / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        shutil.copyfile(ROOT / "test/account_domain_pools/fixture.ml", paired / "fixture.ml")
        (paired / "dune").write_text("""(executable
 (name fixture)
 (modes exe byte)
 (libraries framework-auth.bootstrap framework-auth.browser framework-http framework-http.bootstrap
            caqti-eio eio eio_main))
""")
        paired_modes = ("fixture.exe", "fixture.bc")
        run([*build, *paired_modes], paired, env)
        for binary in paired_modes:
            outcome = run([sys.executable, "-B", "test/with_postgres.py", "--owned-tree",
                           sys.executable, "-B", "test/account_domain_pools/check.py",
                           paired / "_build/default" / binary, producer_build / "examples/demo/main.exe",
                           producer_build / "test/account_login_setup.exe", "lib/crypto/password_stubs.c"],
                          producer, env)
            print(f"{profile}: independently staged paired Auth {binary}\n{outcome}", end="", flush=True)

        rehash = run([sys.executable, "-B", "test/with_postgres.py", sys.executable, "-B",
                      "test/test_account_rehash.py", producer_build / "examples/demo/main.exe",
                      producer_build / "test/account_login_setup.exe",
                      "config/postgresql/account-rehash-grants.sql", live_build / "main.bc.exe"],
                     producer, env)
        print(f"{profile}: independently staged Auth opt-in rehash (custom bytecode)\n{rehash}", end="", flush=True)

        recent = run([sys.executable, "-B", "test/with_postgres.py", sys.executable, "-B",
                      "test/test_account_recent.py", producer_build / "examples/demo/main.exe",
                      producer_build / "test/account_login_setup.exe",
                      "config/postgresql/account-recent-grants.sql", live_build / "main.bc.exe"],
                     producer, env)
        print(f"{profile}: independently staged Auth opt-in recent password (custom bytecode)\n{recent}",
              end="", flush=True)

        consumer.mkdir()
        (consumer / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        dune = consumer / "dune"
        dune.write_text("""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(library
 (name controller)
 (modules controller)
 (libraries framework-core framework-view framework-http))
(library
 (name reviewed)
 (modules reviewed)
 (libraries framework-auth.model framework-auth.credentials framework-auth.admission framework-auth.recovery framework-auth.registration framework-auth.service
            framework-auth.browser framework-auth.bootstrap framework-core framework-http framework-http.internal framework-db framework-crypto eio caqti-eio))
(executable
 (name main)
 (modules main)
 (modes exe byte)
 (libraries controller reviewed))
""")
        ordinary = consumer / "controller.ml"
        ordinary.write_text(PRELUDE)
        (consumer / "reviewed.ml").write_text(REVIEWED)
        (consumer / "reviewed.mli").write_text(REVIEWED_INTERFACE)
        (consumer / "main.ml").write_text("""let () =
  ignore Controller.ready;
  if not (Controller.check_request ()) then failwith "installed structured JSON";
  if Reviewed.canonical "First.Test+Label@EXAMPLE.test" <> Some "first.test+label@example.test"
  then failwith "canonical identity";
  if Option.is_none (Reviewed.peer "abcd") || Option.is_some (Reviewed.peer "abc") then failwith "peer";
  print_endline "independent auth"
""")
        binaries = [*build, "main.exe", "main.bc"]
        run(binaries, consumer, env)
        build_dir = consumer / "_build/default"
        assert run([build_dir / "main.exe"], consumer, env) == "independent auth\n"
        assert run([build_dir / "main.bc"], consumer, env) == "independent auth\n"
        artifact = build_dir / ".controller.objs/byte/controller.cmt"
        info = run(["ocamlobjinfo", artifact], consumer, env)
        stdlib = run(["ocamlc", "-where"], consumer, env).strip()
        expected = {".controller.objs/byte", stdlib, *(str(stage / "lib" / name) for name in PACKAGES)}
        assert load_paths(info, "Visible") == expected, info
        strict = ["ocamlc", "-i", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for package in PACKAGES:
            strict += ["-I", str(stage / "lib" / package)]
        for sublibrary in OWNERS:
            strict += ["-H", str(stage / "lib/framework-auth" / sublibrary)]
        cases = [
            ("let denied = Account_registration.redeem", "Account_registration"),
            ("let denied = Account_registration.reveal", "Account_registration"),
            ("let denied = Account_recovery.redeem", "Account_recovery"),
            ("let denied = Account_recovery.Outbox.claim", "Account_recovery"),
            ("let denied = Account_bootstrap.Paired.prepare", "Account_bootstrap"),
            ("let denied = Account_bootstrap.with_live", "Account_bootstrap"),
            ("let denied = Account_browser.make_live", "Account_browser"),
            ("let denied = Account_browser__Account_bridge.issue_plan", "Account_browser__Account_bridge"),
            ("let denied = Account_service.enter", "Account_service"),
            ("module S = Account_service\nlet denied = S.issue_view", "Account_service"),
            ("let denied = Account_service.Input.login_post", "Account_service"),
            ("let denied = Account_service__.Session_repository.allocate", "Account_service__"),
            ("let denied = Account_service__Account_input.bind", "Account_service__Account_input"),
            ("let denied = Account_service__Session_repository.touch", "Account_service__Session_repository"),
            ("let denied = Admission.validate_pool", "Admission"),
            ("let denied = Admission.reserve_login", "Admission"),
            ("module Alias = Admission\nlet denied = Alias.peer_of_ipv4", "Admission"),
            ("let denied = Admission__Coordinator.reserve", "Admission__Coordinator"),
            ("let denied = Fixture_coordinator.peer_of_ipv4", "Fixture_coordinator"),
            ("let denied = Account_model.Email.of_string", "Account_model"),
            ("let denied = Account_credentials.find", "Account_credentials"),
            ("let denied = Account_service.login", "Account_service"),
            ("let denied = Account_service.clear_view", "Account_service"),
            ("let denied = Account_credentials.read_candidate", "Account_credentials"),
            ("let denied = Account_credentials.version", "Account_credentials"),
            ("let denied = Account_recovery.Outbox.reveal", "Account_recovery"),
            ("let denied = Account_observed.Account_commit_observation.count", "Account_observed"),
            ("module Alias = Account_model\nlet denied = Alias.Email.of_string", "Account_model"),
            ("module Alias = Account_credentials\nlet denied = Alias.Provisioning.insert", "Account_credentials"),
            ("let denied = Account_model__Email.of_string", "Account_model__Email"),
            ("let denied = Account_credentials__Provisioning.insert", "Account_credentials__Provisioning"),
        ]
        for expression, unit in cases:
            ordinary.write_text(PRELUDE + expression + "\n")
            run(binaries, consumer, env, rejection=unit)
            run([*strict, str(ordinary)], consumer, env, rejection=f"Unbound module {unit}")
            print(f"{profile}: strict ordinary compile/retype: Unbound module {unit} "
                  f"({expression.splitlines()[-1]})", flush=True)
        ordinary.write_text(PRELUDE)
        ordinary_intf = ordinary.with_suffix(".mli")
        ordinary_intf.write_text("val forbidden : Account_credentials.snapshot\n")
        run(binaries, consumer, env, rejection="Unbound module Account_credentials")
        ordinary_intf.write_text("val forbidden : Admission.peer\n")
        run(binaries, consumer, env, rejection="Unbound module Admission")
        run([*strict, str(ordinary_intf)], consumer, env, rejection="Unbound module Admission")
        ordinary_intf.write_text("val forbidden : Account_service.committed_issue\n")
        run(binaries, consumer, env, rejection="Unbound module Account_service")
        run([*strict, str(ordinary_intf)], consumer, env, rejection="Unbound module Account_service")
        ordinary_intf.unlink()

        reviewed_ml = consumer / "reviewed.ml"
        reviewed_cases = [
            ('let denied (a : Framework_db.Postgres.Relations.access) = Framework_db.Postgres.Shared_tenant.exec a', "Shared_tenant.change"),
            ('let denied = Account_service.Shared_tenant.read 42L', "Account_service.Recipient.read"),
            ('let denied (x : Account_service.Recipient.read Account_service.Recipient.grant) = Account_service.Shared_tenant.versioned_restore x', "Account_service.Recipient.change"),
            ('let denied (x : Account_service.Recipient.read Account_service.Recipient.grant) = Account_service.Shared_tenant.versioned_force_delete x', "Account_service.Recipient.change"),
            ('let denied (x : Account_service.Recipient.read Account_service.Recipient.grant) = Account_service.Shared_tenant.versioned_change x', "Account_service.Recipient.change"),
            ('let denied (x : Account_service.Recipient.read Account_service.Recipient.grant) = Account_service.Shared_tenant.update x', "Account_service.Recipient.change"),
            ('let denied (x : Account_service.Recipient.read Account_service.Recipient.grant) = Account_service.Shared_tenant.change x', "Account_service.Recipient.change"),
            ('let denied (x : Framework_db.Postgres.Shared_tenant.read Framework_db.Postgres.Shared_tenant.access) = Framework_db.Postgres.Shared_tenant.exec x', "Shared_tenant.change"),
            ('let denied : Account_browser.login_flash = "private payload"', "Account_browser.login_flash"),
            ('let denied : Account_service.Flash.notice = "account address"', "Account_service.Flash.notice"),
            ('let denied : Account_browser.live = ()', "Account_browser.live"),
            ('let denied = Account_browser__Account_bridge.issue_plan', "Unbound module Account_browser__Account_bridge"),
            ('let denied = Account_browser__.Account_bridge.issue_plan', "which is missing"),
            ('let denied : Account_service.committed_issue = ()', "Account_service.committed_issue"),
            ('let denied : Account_service.Input.login_post = ()', "Account_service.Input.login_post"),
            ('let denied : Account_service.Input.recipient_post_read = ()', "Account_service.Input.recipient_post_read"),
            ('let denied ~pool v s a (x : Account_service.Input.recipient_post_read) = Account_service.Recipient.with_change ~pool v s a x', "Account_service.Input.recipient_change"),
            ('let denied ~pool v s a x = Account_service.Recipient.with_post_reader ~pool v s a x (fun (_ : Account_service.Recipient.change Account_service.Recipient.grant) -> Ok ())', "Account_service.Recipient.read"),
            ("let denied ~pool ~form v s a x = Account_service.Recipient.with_form_feedback ~pool ~form v s a x "
             "(fun (_ : Account_service.Recipient.change Account_service.Recipient.grant) _ -> Ok ())",
             "Account_service.Recipient.read"),
            ("let denied ~pool ~form v s a x = Account_service.Recipient.with_form_feedback ~pool ~form v s a x "
             "(fun _ (_ : (_, Framework_core.Validation.error list) result) -> Ok ())",
             "string list"),
            ("let denied (schema : string Framework_core.Validation.t) : string Account_service.Input.protected_form = schema",
             "Account_service.Input.protected_form"),
            ('let denied : Account_service.Input.logout_post = ()', "Account_service.Input.logout_post"),
            ('let denied = Account_service.Input.consume', "Unbound value Account_service.Input.consume"),
            ("module J = Framework_core.Structured_json\nlet denied (raw : J.error) : J.Diagnostic.t = raw", "J.Diagnostic.t"),
            ("let denied (x : Account_service.Input.recipient_post_read) "
             ": Account_service.Input.recipient_change = x", "Account_service.Input.recipient_change"),
            ('let denied = Account_service__Session_repository.allocate', "Unbound module Account_service__Session_repository"),
            ('let denied = Account_service__.Session_repository.allocate', "which is missing"),
            ('let denied = Account_service.Issue ()', "Unbound constructor Account_service.Issue"),
            ('let denied = Account_service.Clear ()', "Unbound constructor Account_service.Clear"),
            ('let denied : Account_service.committed_clear = ()', "Account_service.committed_clear"),
            ('let denied a (x : Account_service.committed_issue) = Account_service.clear_view a x', "Account_service.committed_clear"),
            ('let denied a (x : Account_service.committed_clear) = Account_service.issue_view a x', "Account_service.committed_issue"),
            ('let denied : Account_credentials.candidate = ()', "Account_credentials.candidate"),
            ('let denied : Account_credentials.version = (1L, 1L, 1L)', "Account_credentials.version"),
            ('let denied = Account_credentials.Version (1L, 1L, 1L)', "Unbound constructor Account_credentials.Version"),
            ('let denied = Account_observed.Account_commit_observation.count', "Unbound module Account_observed"),
            ('let denied = Account_service.home ()', "Account_service.t"),
            ('let denied (x : Account_service.csrf) : Account_service.session = x', "Account_service.session"),
            ('let denied : Admission.peer = "abcd"', "Admission.peer"),
            ('let denied = Admission.sweep', "Unbound value Admission.sweep"),
            ('let denied = Admission.Coordinator.reserve', "Unbound module Admission.Coordinator"),
            ('let denied = Admission.of_pool ~policy:()', "cannot be applied"),
            ('let denied = Account_model.Email.to_string "raw"', "Account_model.Email.t"),
            ("let denied : Account_credentials.snapshot = ()", "Account_credentials.snapshot"),
            ("let denied = Framework_crypto_persistence.Password.record_to_string", "Unbound module Framework_crypto_persistence"),
        ]
        reviewed_cases.extend([
            ("let denied (ordinary : Framework_db.Postgres.runtime Framework_db.Postgres.Config.t) "
             ": Account_bootstrap.rehash_config = ordinary", "Account_bootstrap.rehash_config"),
            ("let denied (promotion : Account_bootstrap.rehash_config) "
             ": Framework_db.Postgres.runtime Framework_db.Postgres.Config.t = promotion",
             "Framework_db.Postgres.Config.t"),
        ])
        reviewed_cases.extend([
            ("let denied (ordinary : Framework_db.Postgres.runtime Framework_db.Postgres.Config.t) "
             ": Account_bootstrap.recent_config = ordinary", "Account_bootstrap.recent_config"),
            ("module R = Account_service.Recent\n"
             "let denied (proof : R.email R.confirmation) : R.expiry R.confirmation = proof", "R.email"),
            ("module R = Account_service.Recent\n"
             "let denied (proof : (R.email,Account_service.Recipient.read) R.grant) "
             ": (R.email,Account_service.Recipient.change) R.grant = proof", "Account_service.Recipient.read"),
        ])
        for expression, diagnostic in reviewed_cases:
            reviewed_ml.write_text(REVIEWED + expression + "\n")
            run(binaries, consumer, env, rejection=diagnostic)
            print(f"{profile}: installed abstraction/compiler: {diagnostic} ({expression})", flush=True)
        # A real installed alias compiles with explicit owner access. The
        # ordinary policy still rejects its normalised declaration identity.
        reviewed_ml.write_text("module Alias = Account_credentials\n" + REVIEWED.replace("Account_credentials.id", "Alias.id"))
        run(binaries, consumer, env)
        policy = producer / "_build/default/bin/policy_main.exe"
        reviewed_artifact = build_dir / ".reviewed.objs/byte/reviewed"
        run([policy, "--build-root", build_dir, reviewed_artifact.with_suffix(".cmt")],
            consumer, env, rejection="restricted-module")
        run([policy, "--build-root", build_dir, "--interface", reviewed_artifact.with_suffix(".cmti")],
            consumer, env, rejection="restricted-module")
        assert run([build_dir / "main.exe"], consumer, env) == "independent auth\n"
        # Isolate Admission's identity in both artifacts, so another restricted
        # import cannot accidentally make its policy test pass.
        reviewed_ml.write_text("module A = Admission\nlet peer = A.peer_of_ipv4\n")
        (consumer / "reviewed.mli").write_text("val peer : string -> Admission.peer option\n")
        run([*build, "reviewed.cma"], consumer, env)
        for suffix, mode in [(".cmt", []), (".cmti", ["--interface"])]:
            run([policy, "--build-root", build_dir, *mode, reviewed_artifact.with_suffix(suffix)],
                consumer, env, rejection="restricted-module")
        # Isolate the actual service owner in both artifacts, with no other restricted import.
        reviewed_ml.write_text("module S = Account_service\nlet identity (proof : S.committed_issue) = proof\n")
        (consumer / "reviewed.mli").write_text(
            "val identity : Account_service.committed_issue -> Account_service.committed_issue\n")
        run([*build, "reviewed.cma"], consumer, env)
        for suffix, mode in [(".cmt", []), (".cmti", ["--interface"])]:
            run([policy, "--build-root", build_dir, *mode, reviewed_artifact.with_suffix(suffix)],
                consumer, env, rejection="restricted-module")
        for owner, type_name in (("Account_browser", "live"), ("Account_bootstrap", "start_error"), ("Account_recovery", "digest"), ("Account_registration", "digest")):
            reviewed_ml.write_text(f"module B = {owner}\nlet identity (x:B.{type_name}) = x\n")
            (consumer / "reviewed.mli").write_text(f"val identity : {owner}.{type_name} -> {owner}.{type_name}\n")
            run([*build, "reviewed.cma"], consumer, env)
            for suffix, mode in [(".cmt", []), (".cmti", ["--interface"])]:
                run([policy, "--build-root", build_dir, *mode, reviewed_artifact.with_suffix(suffix)],
                    consumer, env, rejection="restricted-module")
        exposed_types = {
            "Account_model": "Email.t", "Account_credentials": "candidate", "Admission": "peer",
            "Account_registration": "digest", "Account_recovery": "digest", "Account_service": "committed_issue", "Account_browser": "live", "Account_bootstrap": "start_error",
        }
        for owner, owned_type in exposed_types.items():
            for operator in ("=", ":="):
                signature = f"module Selected {operator} {owner}\nval ready : unit\n"
                ordinary_signature = signature
                dune_error = f"Unbound module {owner}"
                if operator == "=":
                    ordinary_signature += f"val reexport : Selected.{owned_type} -> Selected.{owned_type}\n"
                    dune_error = f"{owner}, which is missing"
                ordinary_intf.write_text(ordinary_signature)
                run([*build, "controller.cma"], consumer, env, rejection=dune_error)
                run([*strict, str(ordinary_intf)], consumer, env, rejection=f"Unbound module {owner}")
                ordinary_intf.unlink()
                value = f"module Selected = {owner}\n" if operator == "=" else ""
                reviewed_ml.write_text(value + "let ready = ()\n")
                (consumer / "reviewed.mli").write_text(signature)
                run([*build, "reviewed.cma"], consumer, env)
                run([policy, "--build-root", build_dir, "--interface", reviewed_artifact.with_suffix(".cmti")],
                    consumer, env, rejection=f"restricted-module: {owner}")
                if operator == "=":
                    run([policy, "--build-root", build_dir, reviewed_artifact.with_suffix(".cmt")],
                        consumer, env, rejection=f"restricted-module: {owner}")
                print(f"{profile}: {owner} signature {operator} Dune {dune_error}; strict retype unbound; explicit owner compiled, "
                      "typed policy restricted-module", flush=True)
        print(f"{profile}: independently installed Auth package and native/byte reviewed consumers ran; "
              "strict direct, alias, fabricated wrapped name, interface and credential abstraction cases passed",
              flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    parser.add_argument("--inventory", type=Path)
    options = parser.parse_args()
    qualify(options.profile, options.inventory)
