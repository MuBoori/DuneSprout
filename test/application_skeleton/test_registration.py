"""Build and install the opt-in registration profile, then exercise owned browser and delivery paths."""
import argparse
from copy import deepcopy
from email import policy
from email.parser import BytesParser
import hashlib
from functools import partial
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from urllib.parse import urlencode

from test_generator import ROOT, installed, run, snapshot


def generate_registration(generator, work, env, *, frontend=False, recovery=False):
    args = [generator, "registration-notes", "--authenticated", "--registration", "--json"]
    if frontend:
        args += ["--frontend"]
    if recovery:
        args += ["--recovery"]
    rejected = json.loads(run([generator, "unlinked", "--registration", "--json"], work, env, code=2))
    assert rejected["error"]["code"] == "invalid_profile"
    assert not (work / "unlinked").exists()
    preprovisioned = json.loads(run([generator, "unlinked", "--authenticated", "--preview", "--json"], work, env))
    assert all("registration" not in row["path"] for row in preprovisioned["data"]["files"])
    preview = run([*args, "--preview"], work, env)
    assert preview == run([*args, "--preview"], work, env)
    app = work / "registration-notes"
    assert not app.exists()
    assert json.loads(run(args, work, env))["ok"]
    assert snapshot(app) == {
        entry["path"]: hashlib.sha256(entry["content"].encode()).hexdigest()
        for entry in json.loads(preview)["data"]["files"]}
    return app


def qualify_domain_refusal(executable, deployment, env):
    # Even the core account binding cannot resolve. Count one reaches it;
    # unsupported counts must refuse before any linked extension or service.
    settings = dict(env, FRAMEWORK_ENV="test", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid",
                    FRAMEWORK_REGISTRATION_KEY_FILE="/missing", FRAMEWORK_RECOVERY_KEY_FILE="/missing",
                    FRAMEWORK_ASSET_ROOT="/missing")
    help_text = " ".join(run([executable, "serve", "--help=plain"], deployment, settings).split())
    assert "Number of HTTP serving domains (1 only)." in help_text, help_text
    for count in range(1, 5):
        rejected = subprocess.run([executable, "serve", f"--http-domains={count}"], cwd=deployment,
                                  env=settings, text=True, capture_output=True, timeout=5)
        message = ("Invalid configuration setting FRAMEWORK_ACCOUNTS_DATABASE_URL." if count == 1
                   else "This account extension requires one HTTP domain.")
        assert (rejected.returncode, rejected.stdout, rejected.stderr) == (2, "", message + "\n")
    print(f"Installed {executable.name} refused counts 2 through 4 before core account configuration.")


def qualify_standalone_extensions(work, env, profile):
    for extension in ("registration", "recovery"):
        name = extension + "-only"
        run(["framework-new", name, "--authenticated", "--" + extension, "--json"], work, env)
        app = work / name
        package = "app-" + name
        run(["dune", "build", "--profile", profile, package + ".install"], app, env)
        deployment = work / (name + "-deployment")
        run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
        qualify_domain_refusal(deployment / "bin" / package, deployment, env)


def qualify_registration(app, env, profile):
    package = "app-" + app.name
    if profile != "dev":
        # Development builds turn warnings into errors: an unused generated
        # binding must fail here even when the release profile is qualified.
        run(["dune","build","--profile","dev","@all"], app, env)
    run(["dune","build","--profile",profile,"@all","@runtest",package + ".install"], app, env)
    deployment = app.parent / "registration-deployment"
    run(["dune","install","--profile",profile,"--prefix",deployment,package], app, env)
    executable = deployment / "bin" / package
    assets = deployment / "share" / package / "public"
    offline = dict(env, FRAMEWORK_ENV="unreadable-offline", FRAMEWORK_RECOVERY_DATABASE_URL="unreadable-offline",
                   FRAMEWORK_RECOVERY_WORKER_DATABASE_URL="unreadable-offline",
                   FRAMEWORK_RECOVERY_KEY_FILE="unreadable-offline", FRAMEWORK_ASSET_ROOT="unreadable-offline")
    qualify_domain_refusal(executable, deployment, env)
    from test_generator import qualify_docs, qualify_numeric_routes
    qualify_docs(executable, app, offline)
    review = json.loads(run([executable,"inspect","--json"], deployment, offline))
    recovery = (app / "bootstrap/recovery_bootstrap.ml").is_file()
    contract = "inspect-output-v12" if recovery else "inspect-output-v11"
    schema = json.loads((ROOT / "docs" / (contract + ".schema.json")).read_text())
    sys.path.insert(0,str(ROOT / "test"))
    from discovery_schema import DiscoverySchema
    assert DiscoverySchema(schema).accepts(review)
    embedded = json.loads(run([executable,"schema",contract,"--json"], deployment, env))
    assert embedded["data"]["document"] == schema
    listed = json.loads(run([executable,"schema","--json"], deployment, env))["data"]["contracts"]
    assert {name for name in listed if name.startswith("inspect-output-")} == {contract, "inspect-output-v13", "inspect-output-v14", "inspect-output-v15", "inspect-output-v16", "inspect-output-v17", "inspect-output-v18", "inspect-output-v19", "inspect-output-v20", "inspect-output-v21", "inspect-output-v22", "inspect-output-v23", "inspect-output-v24", "inspect-output-v25", "inspect-output-v27", "inspect-output-v28"}
    assert {"make-job-output-v1", "make-repository-output-v1"} <= set(listed)
    commands = {cmd["name"]:cmd for cmd in review["data"]["commands"]}
    assert commands["db:show"]["effect"] == commands["db:table"]["effect"] == "database_read"
    assert {"db-show-v1","db-table-v1"} <= set(listed)
    assert commands["make:repository"]["effect"] == "workspace_write"
    assert commands["make:repository:preview"]["effect"] == "offline_read"
    assert commands["make:job"]["effect"] == "workspace_write"
    assert commands["make:job:preview"]["effect"] == "offline_read"
    assert commands["registration:key-init"]["effect"] == "workspace_write"
    assert commands["registration:deliver-once"]["effect"] == "database_write_local_mail"
    registration = [route for route in review["data"]["routes"] if route["name"].startswith("accounts.registration.")]
    assert {(r["method"],r["path"],r["csrf"],r["access"]["policy"]) for r in registration} == {
        ("GET","/register","safe_method","accounts.anonymous"),
        ("POST","/register","required","accounts.anonymous"),
        ("GET","/verify-email","safe_method","accounts.anonymous"),
        ("POST","/verify-email","required","accounts.anonymous")}
    if (app / "public/static/notes.js").is_file():
        assert (assets / "static/notes.js").read_bytes() == (app / "public/static/notes.js").read_bytes()
        assert (assets / "static/notes.css").read_bytes() == (app / "public/static/notes.css").read_bytes()
        routes = {(entry["method"], entry["path"]): entry for entry in review["data"]["routes"]}
        assert routes["GET", "/notes-app"]["access"]["kind"] == "public"
        assert routes["GET", "/account/notes/data"]["access"] == {
            "kind": "protected", "policy": "accounts.authenticated"}
    if recovery:
        qualify_standalone_extensions(app.parent, env, profile)
        assert commands["recovery:key-init"]["effect"] == "workspace_write"
        assert commands["recovery:deliver-once"]["effect"] == "database_write_local_mail"
        for field,value in (("effect","database_read"), ("json_output",True), ("name","unreviewed:deliver")):
            altered = deepcopy(review)
            next(item for item in altered["data"]["commands"] if item["name"] == "recovery:deliver-once")[field] = value
            assert not DiscoverySchema(schema).accepts(altered), field
        recovery_routes = [r for r in review["data"]["routes"] if r["name"].startswith("accounts.recovery.")]
        assert {(r["method"],r["path"],r["csrf"],r["access"]["policy"]) for r in recovery_routes} == {
            ("GET","/forgot-password","safe_method","accounts.anonymous"),
            ("POST","/forgot-password","required","accounts.anonymous"),
            ("GET","/reset-password","safe_method","accounts.anonymous"),
            ("POST","/reset-password","required","accounts.anonymous")}
    # The audit cases need no browser: run them before the native browser stage.
    audited = run([sys.executable,"-B",ROOT / "test/with_postgres.py","--owned-tree",sys.executable,"-B",
                   ROOT / "test/application_skeleton/starter_audit.py",executable,
                   ROOT / "docs/audit-output-v4.schema.json","--variant","authenticated",
                   "--grants",app / "config/account-grants.sql"], deployment, env)
    print(audited.strip())
    granted = run([sys.executable,"-B",ROOT / "test/with_postgres.py","--owned-tree",sys.executable,"-B",
                   ROOT / "test/application_skeleton/starter_grant.py",executable,"--variant","authenticated",
                   "--grants",app / "config/account-grants.sql"], deployment, env)
    print(granted.strip())
    capture = app.parent / "owned-mail"
    capture.mkdir(mode=0o700)
    mta = capture / "capture"
    run(["cc","-std=c11","-D_POSIX_C_SOURCE=200809L","-Wall","-Wextra","-Werror",
         "-o",mta,ROOT / "test/mail/capture_mta.c"], capture, env)
    output = run([sys.executable,"-B",ROOT / "test/with_postgres.py","--owned-tree",sys.executable,"-B",
                  Path(__file__).resolve(),"--owned",executable,app / "config",assets,mta],
                 deployment, env)
    print(output.strip())
    qualify_numeric_routes(app, offline, profile, review["data"])


def owned(exe, grants, assets, mta):
    sys.path.insert(0,str(ROOT / "test"))
    import test_account_browser as native
    import test_account_catalog as catalog
    import test_account_wire as wire

    catalog.require_owned_environment()
    chrome = native.browser_binary(os.environ.get("FRAMEWORK_TEST_CHROME", ""))
    assert chrome, "installed registration gate requires Chrome"
    env = dict(os.environ, FRAMEWORK_ASSET_ROOT=str(assets),
               FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])
    owner, enrollment, worker = "framework_owner_notes", "framework_account_registration", "framework_registration_worker"
    setup = dict(env, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    assert catalog.psql("MIGRATION", "SELECT to_regclass('fw_registration_pending') IS NULL") == "t"
    from check_snapshot import qualify
    qualify(exe, "initial_accounts", env)
    preview = json.loads(run([exe,"migrate","--pretend","--json"], exe.parent, env))
    assert {row["name"] for row in preview["data"]} >= {"create_account_registration","add_registration_admission"}
    assert catalog.psql("MIGRATION", "SELECT to_regclass('fw_registration_pending') IS NULL") == "t"
    run([exe,"migrate","--json"], exe.parent, env)
    recovery = (grants / "account-recovery-worker-grants.sql").exists()
    recovery_role, recovery_worker = "framework_account_recovery", "framework_recovery_worker"
    recovery_roles = (recovery_role, recovery_worker) if recovery else ()
    for role in (owner, enrollment, worker) + recovery_roles:
        catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
    recovery_grants = ("account-recovery-grants.sql","account-recovery-worker-grants.sql") if recovery else ()
    for file in ("account-grants.sql","owner-notes-grants.sql","account-registration-grants.sql",
                 "account-registration-worker-grants.sql") + recovery_grants:
        catalog.psql("MIGRATION", (grants / file).read_text())

    def uri(role):
        return "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],dbname="framework_test",user=role))

    os.environ["FRAMEWORK_TEST_REGISTRATION_WORKER_URI"] = uri(worker)
    for denied in ("INSERT INTO fw_accounts DEFAULT VALUES", "SELECT verifier FROM fw_accounts",
                   "UPDATE fw_accounts SET active=false", "INSERT INTO fw_registration_pending DEFAULT VALUES",
                   "SELECT * FROM fw_registration_request_buckets"):
        catalog.psql("REGISTRATION_WORKER",denied,error="42501")

    addresses = ["first-generated@example.test", "second-generated@example.test"]
    preexisting = "starter-operator@example.test"
    passwords = [secrets.token_urlsafe(28) for _ in range(3)]
    provision = subprocess.run([exe,"account:setup",preexisting], env=setup,
                               input=passwords[2].encode(), capture_output=True, timeout=20)
    assert (provision.returncode,provision.stdout,provision.stderr) == (0,b"Provisioned account\n",b"")

    private = mta.parent
    key = private / "registration.key"
    capture = private / "captured.eml"
    env.update(FRAMEWORK_REGISTRATION_DATABASE_URL=uri(enrollment),
               FRAMEWORK_OWNER_NOTES_DATABASE_URL=uri(owner),
               FRAMEWORK_REGISTRATION_KEY_FILE=str(key),
               FRAMEWORK_REGISTRATION_FROM="registration@example.test",
               FRAMEWORK_REGISTRATION_WORKER_DATABASE_URL=uri(worker),
               FRAMEWORK_REGISTRATION_LOCAL_CAPTURE=str(mta),
               FRAMEWORK_REGISTRATION_CAPTURE_DIR=str(private))
    def table(name, settings=env, code=0):
        return json.loads(run([exe,"db:table",name,"--json"],exe.parent,settings,code=code))

    catalog_only = dict(env, FRAMEWORK_DATABASE_URL="unused", FRAMEWORK_ACCOUNTS_DATABASE_URL="unused",
                        FRAMEWORK_MIGRATION_DATABASE_URL="unused", FRAMEWORK_REGISTRATION_DATABASE_URL="unused",
                        FRAMEWORK_REGISTRATION_WORKER_DATABASE_URL="unused", FRAMEWORK_REGISTRATION_KEY_FILE="/absent")
    metadata = table("fw_accounts", catalog_only)["data"]["columns"]
    assert {column["name"] for column in metadata} == {"id","active","generation","credential_revision"}
    wrong_login = dict(env, FRAMEWORK_OWNER_NOTES_DATABASE_URL=uri(enrollment))
    assert table("fw_accounts", wrong_login, code=2)["error"]["code"] == "invalid_configuration"
    assert run([exe,"registration:key-init"], exe.parent, env) == "Registration key created.\n"
    assert key.stat().st_size == 32 and key.stat().st_mode & 0o777 == 0o600
    prior = hashlib.sha256(key.read_bytes()).digest()
    assert run([exe,"registration:key-init"], exe.parent, env, code=5) == ""
    assert hashlib.sha256(key.read_bytes()).digest() == prior
    assert run([exe,"registration:deliver-once"], exe.parent, env) == "No pending registration delivery.\n"
    assert not capture.exists()
    for outside in ("production","unset"):
        restricted = dict(env)
        if outside == "unset":
            restricted.pop("FRAMEWORK_ENV",None)
        else:
            restricted["FRAMEWORK_ENV"] = outside
        assert run([exe,"registration:deliver-once"], exe.parent, restricted, code=2) == ""
    assert not capture.exists()
    link = private / "key-link"
    link.symlink_to(key)
    oversized = private / "oversized-key"
    oversized.write_bytes(b"x" * 33)
    oversized.chmod(0o600)
    for invalid_key in (link,oversized):
        assert run([exe,"registration:deliver-once"], exe.parent,
                   dict(env, FRAMEWORK_REGISTRATION_KEY_FILE=str(invalid_key)),code=2) == ""
    key.chmod(0o644)
    try:
        assert run([exe,"registration:deliver-once"], exe.parent, env,code=2) == ""
    finally:
        key.chmod(0o600)

    recovery_env = None
    if recovery:
        os.environ["FRAMEWORK_TEST_RECOVERY_WORKER_URI"] = uri(recovery_worker)
        for denied in ("SELECT verifier FROM fw_accounts", "UPDATE fw_accounts SET generation=1",
                       "INSERT INTO fw_recovery_tokens DEFAULT VALUES", "DELETE FROM fw_recovery_tokens",
                       "SELECT * FROM fw_recovery_request_buckets"):
            catalog.psql("RECOVERY_WORKER",denied,error="42501")
        recovery_key = private / "recovery.key"
        env.update(FRAMEWORK_RECOVERY_DATABASE_URL=uri(recovery_role),
                   FRAMEWORK_RECOVERY_KEY_FILE=str(recovery_key))
        assert run([exe,"recovery:key-init"],exe.parent,env) == "Recovery key created.\n"
        assert recovery_key.stat().st_size == 32 and recovery_key.stat().st_mode & 0o777 == 0o600
        original = hashlib.sha256(recovery_key.read_bytes()).digest()
        assert run([exe,"recovery:key-init"],exe.parent,env,code=5) == ""
        assert hashlib.sha256(recovery_key.read_bytes()).digest() == original
        recovery_env = dict(env, FRAMEWORK_RECOVERY_WORKER_DATABASE_URL=uri(recovery_worker),
                            FRAMEWORK_RECOVERY_FROM="recovery@example.test",
                            FRAMEWORK_RECOVERY_LOCAL_CAPTURE=str(mta),
                            FRAMEWORK_RECOVERY_CAPTURE_DIR=str(private))
        assert run([exe,"recovery:deliver-once"],exe.parent,recovery_env) == "No pending recovery delivery.\n"
    def statuses(hops):
        return [item[2]["status"] for item in hops]

    def cookie_pair(browser):
        return {entry["name"].removeprefix("fw-dev-"):entry["value"] for entry in browser.cookies()}

    def queue():
        return catalog.psql("MIGRATION", """
            SELECT count(*), count(mail_ciphertext), coalesce(sum(mail_attempts),0)
            FROM fw_registration_pending
        """)

    with wire.server("--port=0",env=env,exe=exe) as port:
        origin = f"http://127.0.0.1:{port}"
        with native.chrome(chrome) as first, native.chrome(chrome) as second:
            browsers = (first,second)
            replies = []
            for browser,address in zip(browsers,addresses):
                browser.navigate(origin+"/login")
                browser.navigate(origin+"/register")
                hops,body = browser.submit({"email":address})
                assert statuses(hops) == [200] and address.encode() not in body
                replies.append(body)
            assert replies[0] == replies[1] and queue() == "2|2|0" and not capture.exists()
            assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_accounts") == "1"
            pair = cookie_pair(second)
            duplicate = wire.request(port,"POST","/register",pair=pair,
                                     form={"email":preexisting,"_token":pair["csrf"]})
            assert duplicate[0] == 200 and duplicate[2] == replies[1] and queue() == "2|2|0"
            disabled = dict(env)
            disabled.pop("FRAMEWORK_REGISTRATION_LOCAL_CAPTURE")
            assert run([exe,"registration:deliver-once"],exe.parent,disabled,code=2) == ""
            assert run([exe,"registration:deliver-once"],exe.parent,
                       dict(env,FRAMEWORK_REGISTRATION_WORKER_DATABASE_URL=uri(enrollment)),code=2) == ""
            assert queue() == "2|2|0" and not capture.exists()
            secrets_by_address = {}
            for _ in addresses:
                handoff = run([exe,"registration:deliver-once"],exe.parent,env)
                assert handoff == "Registration delivery handed to local capture.\n"
                message = BytesParser(policy=policy.default).parsebytes(capture.read_bytes())
                capture.unlink()
                address = str(message["To"])
                assert address in addresses and address not in secrets_by_address
                assert message["Subject"] == "Verify your email"
                code = message.get_body().get_content().splitlines()[2]
                assert len(code) == 43 and code not in handoff
                secrets_by_address[address] = code
            assert queue() == "2|0|2" and not capture.exists()
            assert run([exe,"registration:deliver-once"],exe.parent,env) == "No pending registration delivery.\n"
            for browser,address,password in zip(browsers,addresses,passwords):
                code = secrets_by_address[address]
                browser.navigate(origin+"/verify-email")
                hops,body = browser.submit({"code":code,"password":password,"confirm":password})
                assert statuses(hops) == [200] and b"Email verified" in body and code.encode() not in body
                browser.navigate(origin+"/login")
                assert statuses(browser.submit({"email":address,"password":password})[0]) == [303,200]
                browser.navigate(origin+"/account/notes")
                marker = address.split("-")[0] + " opaque note"
                assert statuses(browser.submit({"body":marker})[0]) == [303,200]
            for browser,allowed,hidden in [(first,b"first opaque note",b"second opaque note"),
                                           (second,b"second opaque note",b"first opaque note")]:
                hops,body = browser.navigate(origin+"/account/notes")
                assert statuses(hops) == [200] and allowed in body and hidden not in body
            if (assets / "static/notes.js").is_file():
                from notes_frontend_browser import qualify_frontend
                qualify_frontend(first, second, origin, port, wire, cookie_pair, catalog,
                                 {"email": addresses[1], "password": passwords[1]})
            browser = second
            browser.navigate(origin+"/account")
            assert statuses(browser.submit()[0]) == [303,303,200]
            browser.navigate(origin+"/login")
            assert statuses(browser.submit({"email":preexisting,"password":passwords[2]})[0]) == [303,200]
            if recovery:
                assert recovery_env is not None
                address, old = addresses[0], passwords[0]
                first.navigate(origin+"/account")
                assert statuses(first.submit()[0]) == [303,303,200]
                first.navigate(origin+"/login")
                assert statuses(first.submit({"email":address,"password":old})[0]) == [303,200]
                current = wire.request(port,"GET","/account/notes",pair=cookie_pair(first))
                assert current[0] == 200 and b"first opaque note" in current[2]
                old_pair = cookie_pair(first)
                with native.chrome(chrome) as reset:
                    reset.navigate(origin+"/login")
                    reset.navigate(origin+"/forgot-password")
                    anonymous_pair = cookie_pair(reset)
                    rejected = wire.request(port,"POST","/forgot-password",pair=anonymous_pair,
                                            form={"email":address,"_token":"invalid"})
                    assert rejected[0] == 403
                    denied_origin = wire.request(port,"POST","/forgot-password",pair=anonymous_pair,origin=False,
                                                 form={"email":address,"_token":anonymous_pair["csrf"]})
                    assert denied_origin[0] == 403
                    assert wire.request(port,"GET","/reset-password?code=" + "A"*43,pair=anonymous_pair)[0] == 400
                    replies = []
                    for email in ("unknown-generated@example.test", address):
                        reset.navigate(origin+"/forgot-password")
                        hops,body = reset.submit({"email":email})
                        assert statuses(hops) == [200] and email.encode() not in body
                        replies.append(body)
                    assert replies[0] == replies[1] and not capture.exists()
                    assert catalog.psql("MIGRATION","SELECT count(mail_ciphertext) FROM fw_recovery_tokens") == "1"
                    assert run([exe,"recovery:deliver-once"],exe.parent,env,code=2) == ""
                    assert run([exe,"recovery:deliver-once"],exe.parent,
                               dict(recovery_env,FRAMEWORK_RECOVERY_WORKER_DATABASE_URL=uri(recovery_role)),code=2) == ""
                    assert run([exe,"recovery:deliver-once"],exe.parent,
                               dict(recovery_env,FRAMEWORK_ENV="production"),code=2) == ""
                    assert not capture.exists()
                    handoff = run([exe,"recovery:deliver-once"],exe.parent,recovery_env)
                    assert handoff == "Recovery delivery handed to local capture.\n"
                    message = BytesParser(policy=policy.default).parsebytes(capture.read_bytes())
                    capture.unlink()
                    assert str(message["To"]) == address and message["Subject"] == "Local password reset"
                    code = message.get_body().get_content().splitlines()[2]
                    assert len(code) == 43 and code not in handoff and address not in handoff
                    assert run([exe,"recovery:deliver-once"],exe.parent,recovery_env) == "No pending recovery delivery.\n"
                    assert not capture.exists()
                    new = secrets.token_urlsafe(28)
                    reset.navigate(origin+"/reset-password")
                    hops,body = reset.submit({"code":code,"password":new,"confirm":new})
                    assert statuses(hops) == [200] and b"Password updated" in body
                    assert code.encode() not in body and new.encode() not in body
                    reset.navigate(origin+"/reset-password")
                    hops,body = reset.submit({"code":code,"password":old,"confirm":old})
                    assert statuses(hops) == [200] and b"invalid" in body
                    assert wire.request(port,"GET","/account",pair=old_pair)[0] == 403
                    denied = wire.request(port,"POST","/login",pair=anonymous_pair,
                                          form={"email":address,"password":old,"_token":anonymous_pair["csrf"]})
                    assert denied[0] == 403
                    reset.navigate(origin+"/login")
                    assert statuses(reset.submit({"email":address,"password":new})[0]) == [303,200]
                    hops,body = reset.navigate(origin+"/account/notes")
                    assert statuses(hops) == [200] and b"first opaque note" in body and b"second opaque note" not in body
                assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_recovery_tokens") == "0"
    assert queue() == "0|0|0"
    assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_verified_emails") == "2"
    assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_accounts") == "3"
    if recovery:
        print("Generated recovery passed native reset, single use, prior session revocation, and replacement sign-in.")
    print("Generated registration passed two native enrollments, durable worker capture, owner isolation and preprovisioned sign-in.")
    from generated_account_rehash import check_generated_rehash
    check_generated_rehash(exe, env, grants)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile",choices=("dev","release"),default="release")
    parser.add_argument("--frontend", action="store_true")
    parser.add_argument("--recovery", action="store_true")
    parser.add_argument("--owned",nargs=4,type=Path)
    args = parser.parse_args()
    if args.owned:
        owned(*[path.resolve() for path in args.owned])
    else:
        installed(args.profile,generate_project=partial(generate_registration, frontend=args.frontend, recovery=args.recovery),
                  qualify=qualify_registration,
                  extra_packages=("framework-auth","framework-crypto","framework-mail","framework-account-registration") +
                                 (("framework-account-recovery",) if args.recovery else ()))
