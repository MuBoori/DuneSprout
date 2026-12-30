"""Exercise staged password promotion on an independently installed starter."""
import os
from pathlib import Path
import secrets
import subprocess
from urllib.parse import urlencode

import test_account_catalog as catalog
import test_account_wire as wire


def check_generated_rehash(executable, env, grants, *, domains=1):
    catalog.require_owned_environment()
    env = dict(env)
    setting = "FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL"
    env.pop(setting, None)
    email = "generated-rehash@example.test"
    password = secrets.token_urlsafe(32)
    setup = dict(env, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    result = subprocess.run([executable, "account:setup", email], env=setup,
                            input=password.encode(), capture_output=True, timeout=15)
    assert result.returncode == 0, "generated rehash fixture setup rejected"

    def stored_profile():
        return catalog.psql("MIGRATION", f"""SELECT split_part(verifier,'$',1),generation,credential_revision
            FROM public.fw_accounts WHERE email_key='{email}'""")

    def sign_in(port):
        pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
        return wire.request(port, "POST", "/login", pair=pair,
                            form={"_token": pair["csrf"], "email": email, "password": password})

    def uri(role, database="framework_test"):
        return "postgresql:///?" + urlencode({
            "host": os.environ["FRAMEWORK_TEST_SOCKET"], "dbname": database, "user": role})

    mixed = ("--port=0", f"--http-domains={domains}", "--account-passwords=mixed")
    promote = ("--port=0", f"--http-domains={domains}", "--account-passwords=promote")
    assert catalog.psql("MIGRATION", "SELECT to_regclass('public.fw_account_rehash_v2') IS NULL") == "t"
    assert stored_profile() == "fw-argon2id-v1|1|1"
    unusable = dict(env, **{setting: "redacted-promotion-sentinel"})
    wire.refused(promote, env, 2, f"Missing configuration setting {setting}.", exe=executable)
    wire.refused(promote, unusable, 2, f"Invalid configuration setting {setting}.", exe=executable)
    wire.refused(promote, dict(unusable, FRAMEWORK_ENV="production"), 3,
                 "Production listener disabled.", exe=executable)
    with wire.server("--port=0", env=unusable, exe=executable) as legacy:
        active = wire.pair_redirect(sign_in(legacy), "/account")
        assert wire.request(legacy, "GET", "/account/notes", pair=active)[0] == 200
    with wire.server(*mixed, env=unusable, exe=executable) as port:
        active = wire.pair_redirect(sign_in(port), "/account")
        assert stored_profile() == "fw-argon2id-v1|1|1"
        catalog.psql("ADMIN", """CREATE ROLE framework_account_rehash LOGIN;
            GRANT CONNECT ON DATABASE framework_test TO framework_account_rehash""")
        catalog.psql("MIGRATION", (Path(grants) / "account-rehash-grants.sql").read_text())
        valid_uri = uri("framework_account_rehash")
        for invalid in (uri("framework_account"), uri("framework_account_rehash", "other_database")):
            wire.refused(promote, dict(env, **{setting: invalid}), 2,
                         f"Invalid configuration setting {setting}.", exe=executable)
        opted_in = dict(env, **{setting: valid_uri})
        swapped = dict(opted_in, FRAMEWORK_ACCOUNTS_DATABASE_URL=valid_uri)
        for flags in (("--port=0",), mixed, promote):
            wire.refused(flags, swapped, 2,
                         "Invalid configuration setting FRAMEWORK_ACCOUNTS_DATABASE_URL.", exe=executable)
        with wire.server(*promote, env=opted_in, exe=executable) as writer:
            upgraded = wire.pair_redirect(sign_in(writer), "/account")
            assert stored_profile() == "fw-argon2id-v2|1|2"
            assert wire.request(writer, "GET", "/account/notes", pair=upgraded)[0] == 200
        assert wire.request(port, "GET", "/account/notes", pair=active)[0] == 200
        mixed_session = wire.pair_redirect(sign_in(port), "/account")
        assert wire.request(port, "GET", "/account/notes", pair=mixed_session)[0] == 200
        assert stored_profile() == "fw-argon2id-v2|1|2"
    with wire.server("--port=0", env=unusable, exe=executable) as legacy:
        wire.clean(sign_in(legacy), 403)
    print("Generated account rehash passed separate promotion, default and mixed reads, and owner-private notes.")
