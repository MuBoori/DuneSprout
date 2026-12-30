"""framework-grant: seed custody for grant:key-init and exclusive issuance for grant:issue.

Every case runs and is reported. Seeds and grants are created per run in owned
temporary directories and are never printed: the cases only assert that no
output carries the seed in raw, hex or base64 form.
"""
import base64
import json
import os
import shutil
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

grant_exe, verifier, schema_path = (Path(arg).resolve() for arg in sys.argv[1:4])
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema  # noqa: E402

SCHEMA = DiscoverySchema(json.loads(schema_path.read_text()))
failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as error:  # noqa: BLE001 - every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(error).__name__}: {str(error)[:600]}", flush=True)
        return function
    return register


BASE_ENV = {k: v for k, v in os.environ.items() if not k.startswith(("FRAMEWORK_", "PG", "CAQTI_"))}


def grant(*args, env=None, cwd=None):
    return subprocess.run([grant_exe, *args], capture_output=True, text=True, timeout=60,
                          env=dict(BASE_ENV, **(env or {})), cwd=cwd)


def envelope(result, operation, *, ok=True, code=None, status=None):
    assert result.stdout.count("\n") == 1 and result.stdout.endswith("\n"), (result.stdout, result.stderr)
    value = json.loads(result.stdout)
    assert SCHEMA.accepts(value), value
    assert value["operation"] == operation and value["ok"] is ok, value
    if not ok:
        assert value["error"]["code"] == code, value
        assert result.returncode == status, (result.returncode, value)
    else:
        assert result.returncode == 0, (result.returncode, value)
    return value


def private_dir(root, name="keys", mode=0o700):
    path = Path(root) / name
    path.mkdir()
    path.chmod(mode)
    return path


def seed_forms(seed):
    return [seed.hex(), seed.hex().upper(), base64.b64encode(seed).decode(),
            base64.urlsafe_b64encode(seed).decode().rstrip("=")]


def assert_no_seed(seed, *texts):
    for text in texts:
        for form in seed_forms(seed):
            assert form not in text, "seed bytes in output"


def key_init(directory):
    key = directory / "operator.seed"
    result = grant("grant:key-init", "--json", env={"FRAMEWORK_OPERATOR_KEY_FILE": str(key)})
    value = envelope(result, "grant:key-init")
    public = directory.parent / "operator.pub"
    public.write_text(value["data"]["public_key"] + "\n")
    return key, public, value


ROOT = Path(tempfile.mkdtemp(prefix="fw-grant-issue-")).resolve()
ROOT.chmod(0o700)
KEYS = private_dir(ROOT)
try:
    KEY, PUBLIC, KEY_INIT = key_init(KEYS)
    SEED = KEY.read_bytes()
except Exception as error:  # noqa: BLE001 - reported; every case then fails on its own
    failures.append("setup")
    print(f"FAIL setup: {type(error).__name__}: {str(error)[:600]}", flush=True)
    KEY, PUBLIC, KEY_INIT, SEED = KEYS / "operator.seed", ROOT / "operator.pub", None, bytes(range(32))
OUT = private_dir(ROOT, "grants")
REQUEST = ["--application", "framework-demo", "--app-version", "0.1.0~dev", "--operation", "notes:delete",
           "--class", "write", "--installation", "0123456789abcdef0123456789abcdef", "--lifetime-s", "600",
           "--uses", "1"]
ARGS = ["--", "5", "--force", "--json"]
SIGNING = {"FRAMEWORK_OPERATOR_KEY_FILE": str(KEY)}
counter = [0]


def fresh_output():
    counter[0] += 1
    return OUT / f"grant-{counter[0]}.txt"


def verify(path, unattended=False):
    args = [verifier, "verify", PUBLIC, path] + (["unattended"] if unattended else [])
    return subprocess.run(args, capture_output=True, text=True, timeout=60, check=True).stdout.strip()


@case("grant:key-init creates a 0600 seed and prints only status, key ID and public key")
def _():
    data = KEY_INIT["data"]
    assert set(data) == {"status", "key_id", "public_key"}, data
    assert data["status"] == "created" and data["key_id"] == "framework-operator-1"
    assert len(data["public_key"]) == 2603
    info = os.lstat(KEY)
    assert stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_size == 32
    assert info.st_uid == os.geteuid() and info.st_nlink == 1
    assert sorted(p.name for p in KEYS.iterdir()) == ["operator.seed"]
    assert_no_seed(SEED, json.dumps(KEY_INIT))
    # Text mode prints the same fields.
    other = private_dir(ROOT, "text-keys")
    result = grant("grant:key-init", env={"FRAMEWORK_OPERATOR_KEY_FILE": str(other / "seed")})
    assert result.returncode == 0 and not result.stderr, result
    head, body = result.stdout.split("\n", 1)
    assert head == "grant:key-init" and set(json.loads(body)) == {"status", "key_id", "public_key"}
    assert_no_seed((other / "seed").read_bytes(), result.stdout)


@case("grant:key-init refuses an existing file and leaves it unchanged")
def _():
    result = grant("grant:key-init", "--json", env={"FRAMEWORK_OPERATOR_KEY_FILE": str(KEY)})
    envelope(result, "grant:key-init", ok=False, code="grant_key_exists", status=4)
    assert KEY.read_bytes() == SEED
    assert_no_seed(SEED, result.stdout, result.stderr)


@case("grant:key-init refuses a symbolic link and a linked directory")
def _():
    directory = private_dir(ROOT, "linked")
    target = directory / "target"
    link = directory / "seed"
    link.symlink_to(target)
    result = grant("grant:key-init", "--json", env={"FRAMEWORK_OPERATOR_KEY_FILE": str(link)})
    value = json.loads(result.stdout)
    assert result.returncode != 0 and not value["ok"], value
    assert not target.exists()
    alias = ROOT / "alias-dir"
    alias.symlink_to(private_dir(ROOT, "real-dir"))
    result = grant("grant:key-init", "--json", env={"FRAMEWORK_OPERATOR_KEY_FILE": str(alias / "seed")})
    envelope(result, "grant:key-init", ok=False, code="invalid_configuration", status=2)
    assert not list((ROOT / "real-dir").iterdir())


@case("grant:key-init refuses group- or world-accessible directories and non-canonical paths")
def _():
    for index, mode in enumerate((0o770, 0o707, 0o750, 0o705, 0o777)):
        directory = private_dir(ROOT, f"open-{index}", mode)
        result = grant("grant:key-init", "--json", env={"FRAMEWORK_OPERATOR_KEY_FILE": str(directory / "seed")})
        envelope(result, "grant:key-init", ok=False, code="invalid_configuration", status=2)
        assert not list(directory.iterdir())
    for path in ("operator.seed", f"{KEYS}/../keys/new.seed", f"{KEYS}//new.seed", f"{KEYS}/./new.seed", ""):
        result = grant("grant:key-init", "--json", env={"FRAMEWORK_OPERATOR_KEY_FILE": path}, cwd=KEYS)
        envelope(result, "grant:key-init", ok=False, code="invalid_configuration", status=2)
    result = grant("grant:key-init", "--json")
    envelope(result, "grant:key-init", ok=False, code="missing_configuration", status=2)
    assert sorted(p.name for p in KEYS.iterdir()) == ["operator.seed"]


@case("grant:issue --pretend prints the canonical unsigned text and writes nothing")
def _():
    output = fresh_output()
    before = sorted(OUT.iterdir())
    result = grant("grant:issue", "--output", str(output), "--pretend", *REQUEST, *ARGS)
    assert result.returncode == 0 and not result.stderr, result
    text = result.stdout
    assert text.endswith("\n") and not text.endswith("\n\n")
    lines = text[:-1].split("\n")
    names = [line.split("=", 1)[0] for line in lines[1:]]
    assert lines[0] == "framework.grant.v1"
    assert names == ["issuer", "grant", "application", "version", "operation", "class", "environment",
                     "installation", "not_before_ms", "expires_ms", "uses", "argc", "arg", "arg", "arg"], names
    fields = dict(line.split("=", 1) for line in lines[1:13])
    assert fields["issuer"] == "framework-operator-1" and fields["environment"] == "production"
    assert fields["class"] == "write" and fields["uses"] == "1" and fields["argc"] == "3"
    assert int(fields["expires_ms"]) - int(fields["not_before_ms"]) == 600000
    assert lines[13:] == ["arg=5", "arg=--force", "arg=--json"]
    assert "signature=" not in text
    assert sorted(OUT.iterdir()) == before and not output.exists()
    # JSON preview, and no seed is read: the setting may be absent.
    result = grant("grant:issue", "--output", str(output), "--pretend", "--json", *REQUEST, *ARGS)
    value = envelope(result, "grant:issue")
    assert value["data"]["status"] == "preview" and value["data"]["text"].startswith("framework.grant.v1\n")
    assert not output.exists()


@case("grant:issue writes the signed grant exclusively to a new 0600 file")
def _():
    output = fresh_output()
    result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS, env=SIGNING)
    value = envelope(result, "grant:issue")
    data = value["data"]
    assert data["status"] == "issued" and data["issuer"] == "framework-operator-1"
    assert (data["application"], data["version"], data["operation"], data["class"], data["uses"], data["argc"]) == (
        "framework-demo", "0.1.0~dev", "notes:delete", "write", 1, 3)
    assert data["expires_ms"] - data["not_before_ms"] == 600000
    info = os.lstat(output)
    assert stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_nlink == 1
    body = output.read_bytes()
    assert len(body) <= 16384 and not body.endswith(b"\n")
    assert f"grant={data['grant']}".encode() in body
    assert verify(output) == "ok write 1 3"
    # The summary carries no signature, argument values or path.
    signature = body.rsplit(b"\nsignature=", 1)[1].decode()
    assert signature not in result.stdout and str(output) not in result.stdout and "--force" not in result.stdout
    assert_no_seed(SEED, result.stdout, result.stderr, body.decode())
    # A second issue to the same path is refused and changes nothing.
    again = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS, env=SIGNING)
    envelope(again, "grant:issue", ok=False, code="grant_file_exists", status=4)
    assert output.read_bytes() == body
    # Two grants for the same request differ in their nonce.
    second = fresh_output()
    envelope(grant("grant:issue", "--output", str(second), "--json", *REQUEST, *ARGS, env=SIGNING), "grant:issue")
    assert second.read_bytes().split(b"\n")[2] != body.split(b"\n")[2]


@case("grant:issue refuses symbolic links, linked directories and non-canonical outputs")
def _():
    target = OUT / "target.txt"
    link = OUT / "link.txt"
    link.symlink_to(target)
    result = grant("grant:issue", "--output", str(link), "--json", *REQUEST, *ARGS, env=SIGNING)
    assert result.returncode != 0 and not json.loads(result.stdout)["ok"], result.stdout
    assert not target.exists()
    alias = ROOT / "grant-alias"
    alias.symlink_to(OUT)
    result = grant("grant:issue", "--output", str(alias / "x.txt"), "--json", *REQUEST, *ARGS, env=SIGNING)
    envelope(result, "grant:issue", ok=False, code="invalid_output", status=2)
    for path in ("grant.txt", f"{OUT}/../grants/y.txt", f"{OUT}//y.txt", ""):
        result = grant("grant:issue", "--output", path, "--json", *REQUEST, *ARGS, env=SIGNING, cwd=OUT)
        envelope(result, "grant:issue", ok=False, code="invalid_output", status=2)
    assert not (OUT / "grant.txt").exists() and not (OUT / "y.txt").exists() and not (OUT / "x.txt").exists()


@case("grant:issue refuses a group- or world-writable or foreign-owned output directory")
def _():
    for index, mode in enumerate((0o770, 0o730, 0o707, 0o777, 0o1777)):
        directory = private_dir(ROOT, f"open-out-{index}", mode)
        output = directory / "grant.txt"
        result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS, env=SIGNING)
        envelope(result, "grant:issue", ok=False, code="invalid_output", status=2)
        assert not output.exists() and not list(directory.iterdir()), mode
        directory.chmod(0o700)
    # A directory owned by another user (root) is refused before any write,
    # whether or not it is writable by this user.
    for foreign in ("/", os.path.realpath("/tmp")):
        if os.lstat(foreign).st_uid == os.geteuid():
            continue
        output = Path(foreign) / f"fw-grant-foreign-{os.getpid()}.txt"
        result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS, env=SIGNING)
        envelope(result, "grant:issue", ok=False, code="invalid_output", status=2)
        assert not output.exists()
    # An owned directory that only others may read or list is accepted.
    readable = private_dir(ROOT, "readable-out", 0o755)
    output = readable / "grant.txt"
    envelope(grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS, env=SIGNING), "grant:issue")
    assert stat.S_IMODE(os.lstat(output).st_mode) == 0o600


@case("grant:issue --pretend needs no --output, and issuing without one is refused")
def _():
    before = sorted(OUT.iterdir())
    result = grant("grant:issue", "--pretend", *REQUEST, *ARGS)
    assert result.returncode == 0 and not result.stderr, result
    assert result.stdout.startswith("framework.grant.v1\n") and "signature=" not in result.stdout
    value = envelope(grant("grant:issue", "--pretend", "--json", *REQUEST, *ARGS), "grant:issue")
    assert value["data"]["status"] == "preview"
    result = grant("grant:issue", "--json", *REQUEST, *ARGS, env=SIGNING)
    envelope(result, "grant:issue", ok=False, code="invalid_output", status=2)
    assert sorted(OUT.iterdir()) == before


@case("a closed stdout ends framework-grant with only the fixed internal_error line")
def _():
    # The shell closes descriptor 1 before exec, so the first write fails.
    for args in (["grant:issue", "--pretend", "--json", *REQUEST, *ARGS],
                 ["grant:issue", "--pretend", *REQUEST, *ARGS],
                 ["grant:key-init", "--json"]):
        result = subprocess.run(["/bin/sh", "-c", 'exec "$0" "$@" >&-', str(grant_exe), *args],
                                capture_output=True, text=True, timeout=60, env=dict(BASE_ENV))
        assert result.returncode == 125, (args, result.returncode, result.stderr)
        assert result.stderr == "internal_error: Command failed unexpectedly\n", (args, result.stderr)
        assert result.stdout == ""


def request_with(**changes):
    values = dict(zip(REQUEST[0::2], REQUEST[1::2]))
    values.update({f"--{k.replace('_', '-')}": v for k, v in changes.items()})
    # One --name=value token each, so a value such as -1 is not an option.
    return [f"{name}={value}" for name, value in values.items()]


@case("grant:issue refuses requests outside the class bounds and the field syntax")
def _():
    invalid = [
        (request_with(uses="2"), ARGS), (request_with(lifetime_s="901"), ARGS),
        (request_with(**{"class": "read"}, uses="1025"), ARGS),
        (request_with(**{"class": "read"}, lifetime_s="86401"), ARGS),
        (request_with(installation="-"), ARGS),
        (request_with(operation="migrate", installation="-", **{"class": "migration"}), ARGS),
        (request_with(**{"class": "admin"}), ARGS), (request_with(**{"class": "Write"}), ARGS),
        (request_with(application="Framework-demo"), ARGS), (request_with(app_version="-1"), ARGS),
        (request_with(operation="Notes:delete"), ARGS), (request_with(installation="0123"), ARGS),
        (request_with(uses="01"), ARGS), (request_with(uses="0"), ARGS), (request_with(lifetime_s="0"), ARGS),
        (request_with(lifetime_s="+60"), ARGS), (request_with(lifetime_s="1e3"), ARGS),
        (REQUEST, ["--", "5", "--grant", "/tmp/x"]), (REQUEST, ["--", "--grant=/tmp/x"]),
        (REQUEST, ["--", *[str(i) for i in range(33)]]), (REQUEST, ["--", "a" * 1025]),
    ]
    for request, args in invalid:
        output = fresh_output()
        for extra in ([], ["--pretend"]):
            result = grant("grant:issue", "--output", str(output), "--json", *extra, *request, *args, env=SIGNING)
            envelope(result, "grant:issue", ok=False, code="invalid_grant_request", status=2)
            assert not output.exists(), request
            assert "/tmp/x" not in result.stdout + result.stderr


@case("grant:issue refuses an abbreviation of --grant before the bound separator")
def _():
    # With Cmdliner's legacy option prefixes a registry would read these as
    # --grant, so no grant may bind them as ordinary arguments.
    refused = [["--", token, "/tmp/x"] for token in ("--g", "--gr", "--gra", "--gran")] + \
        [["--", f"{token}=/tmp/x"] for token in ("--g", "--gr", "--gra", "--gran")] + \
        [["--", "5", "--gra", "/tmp/x"], ["--", "--force", "--g=/tmp/x", "--", "5"]]
    for args in refused:
        output = fresh_output()
        for extra in ([], ["--pretend"]):
            result = grant("grant:issue", "--output", str(output), "--json", *extra, *REQUEST, *args, env=SIGNING)
            envelope(result, "grant:issue", ok=False, code="invalid_grant_request", status=2)
            assert not output.exists(), args
            assert "/tmp/x" not in result.stdout + result.stderr
    # Not an abbreviation of --grant: a shorter token, another option, and
    # any token after the bound separator (a positional value there).
    for args in (["--", "--", "--gra"], ["--", "5", "--", "--g=x"], ["--", "--", "--gr", "x"], ["--", "-g"],
                 ["--", "--gx"], ["--", "--grantee"]):
        output = fresh_output()
        envelope(grant("grant:issue", "--output", str(output), "--json", *REQUEST, *args, env=SIGNING),
                 "grant:issue")
        assert output.exists(), args


@case("grant:issue issues bootstrap, read and unattended grants within their bounds")
def _():
    cases = [
        (request_with(operation="audit:install", installation="-", **{"class": "migration"}), ["--", "--force"],
         False, "ok migration 1 1"),
        (request_with(operation="notes:list", lifetime_s="86400", uses="1024", **{"class": "read"}), [],
         False, "ok read 1024 0"),
        (request_with(operation="schedule:run", lifetime_s="86400", uses="1440") + ["--unattended"],
         ["--", "--force"], True, "ok write 1440 1"),
    ]
    for request, args, unattended, expected in cases:
        output = fresh_output()
        envelope(grant("grant:issue", "--output", str(output), "--json", *request, *args, env=SIGNING),
                 "grant:issue")
        assert verify(output, unattended) == expected, (request, verify(output, unattended))
    # An unattended grant is outside the bounds of an attended operation.
    assert verify(output) == "error out_of_bounds"


@case("grant:issue refuses a missing, misplaced or unsafe seed without writing")
def _():
    output = fresh_output()
    result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS)
    envelope(result, "grant:issue", ok=False, code="missing_configuration", status=2)
    loose = private_dir(ROOT, "loose")
    copy = loose / "seed"
    copy.write_bytes(SEED)
    for mode in (0o644, 0o640, 0o400):
        copy.chmod(mode)
        result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS,
                       env={"FRAMEWORK_OPERATOR_KEY_FILE": str(copy)})
        envelope(result, "grant:issue", ok=False, code="invalid_configuration", status=2)
    copy.chmod(0o600)
    loose.chmod(0o770)
    result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS,
                   env={"FRAMEWORK_OPERATOR_KEY_FILE": str(copy)})
    envelope(result, "grant:issue", ok=False, code="invalid_configuration", status=2)
    loose.chmod(0o700)
    link = KEYS / "seed-link"
    link.symlink_to(KEY)
    result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS,
                   env={"FRAMEWORK_OPERATOR_KEY_FILE": str(link)})
    envelope(result, "grant:issue", ok=False, code="invalid_configuration", status=2)
    link.unlink()
    short = loose / "short"
    short.write_bytes(SEED[:31])
    short.chmod(0o600)
    result = grant("grant:issue", "--output", str(output), "--json", *REQUEST, *ARGS,
                   env={"FRAMEWORK_OPERATOR_KEY_FILE": str(short)})
    envelope(result, "grant:issue", ok=False, code="invalid_configuration", status=2)
    assert not output.exists()
    assert_no_seed(SEED, result.stdout, result.stderr)


@case("help and usage stay Cmdliner text")
def _():
    for args in (["--help=plain"], ["grant:issue", "--help=plain"], ["grant:key-init", "--help=plain"]):
        result = grant(*args)
        assert result.returncode == 0 and "NAME" in result.stdout, result
    result = grant("grant:issue", "--json")
    assert result.returncode == 124 and not result.stdout, result


for directory, _, _ in os.walk(ROOT):
    os.chmod(directory, 0o700)
shutil.rmtree(ROOT)

if failures:
    print(f"{len(failures)} framework-grant case(s) failed", flush=True)
    sys.exit(1)
print("framework-grant issue cases passed")
