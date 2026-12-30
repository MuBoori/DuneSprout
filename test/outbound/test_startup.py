"""Startup: digest-verified snapshot, fail-closed self-check, root and CRL validation (S1, S2, S6).

Every operator file lives under a private directory resolved to its real path
(no symlinked ancestor, none group- or world-writable): startup refuses
anything else, so the built helper is copied there first.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time

from build_c import resolve_prefix
import fixture

probe, helper_build, variant_build, prefix = sys.argv[1:5]
openssl = resolve_prefix(prefix)
failures = []


def case(name):
    def register(function):
        try:
            function()
            print("PASS", name, flush=True)
        except AssertionError as error:
            failures.append(name)
            print("FAIL", name, error, flush=True)
    return register


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


base = Path(tempfile.mkdtemp(prefix="fw-outbound-startup-")).resolve()
base.chmod(0o700)


def private(name, mode=0o700):
    path = base / name
    path.mkdir(mode=mode)
    path.chmod(mode)
    return path


bin_dir = private("bin")
helper = bin_dir / "helper"
variant = bin_dir / "variant"
for source, target in ((helper_build, helper), (variant_build, variant)):
    shutil.copyfile(source, target)
    target.chmod(0o500)
work = private("work")
manifests = private("manifests")
material = private("material")
record = private("record")

pki = fixture.Pki(openssl)
pki.root("root")
pki.root("rsa-root", algorithm="RSA")
pki.root("weak-root", algorithm="ML-DSA-44")
pki.root("imposter", cn="root")
pki.leaf("leaf", "root")
expired = pki.dated_root("expired-root", "20200101000000Z", "20210101000000Z")
future = pki.dated_root("future-root", "20990101000000Z", "21000101000000Z")


def place(name, source, mode=0o600, directory=material):
    path = directory / name
    path.write_bytes(Path(source).read_bytes() if not isinstance(source, bytes) else source)
    path.chmod(mode)
    return path


ROOT = place("root.der", pki.work / "root.der")
place("rsa-root.der", pki.work / "rsa-root.der")
place("weak-root.der", pki.work / "weak-root.der")
place("expired-root.der", expired)
place("future-root.der", future)
place("leaf.der", pki.work / "leaf.der")
place("garbage.der", b"\x30\x03\x02\x01\x00")
GOOD_CRL = place("good.crl.der", pki.crl("root"))
place("bad.crl.der", pki.crl("imposter"))
place("stale.crl.der", pki.crl("root", stale=True))
place("big.der", (pki.work / "root.der").read_bytes() + b"\0" * (32 * 1024))
m = material
HEADER = "framework.outbound.trust.v1\n"
counter = iter(range(10 ** 6))

# The caller's environment stays out, but the probe has to be on the Eio backend that was asked for.
BACKEND = {name: value for name, value in os.environ.items() if name == "EIO_BACKEND"}


def manifest(lines, raw=None, mode=0o600, directory=manifests):
    path = directory / f"trust-{next(counter)}.txt"
    path.write_text(raw if raw is not None else HEADER + "".join(line + "\n" for line in lines))
    path.chmod(mode)
    return path


def run(helper_path, expected, trust, work_directory=work, hold=None, timeout=60, mode=None):
    """The probe's state list as {name: entry}; with `hold`, call hold() while
    the probe waits inside with_started and return (states, held digests);
    with `mode` ("raise" or "litter"), return (states, the rest of stdout)."""
    args = [probe, str(helper_path), expected, str(work_directory), str(trust)] + (
        ["hold"] if hold else [mode] if mode else [])
    started = time.monotonic()
    child = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                             env={"PATH": os.defpath, "LC_ALL": "C", **BACKEND})
    try:
        held = None
        if hold:
            first = child.stdout.readline()
            hold()
            child.stdin.write("\n")
            child.stdin.flush()
            held = json.loads(child.stdout.readline())
            # Nothing may follow; read what the text buffer holds as well,
            # since communicate() reads only the underlying pipe.
            child.stdin.close()
            killer = threading.Timer(timeout, child.kill)
            killer.start()
            try:
                out, err = child.stdout.read(), child.stderr.read()
                child.wait()
            finally:
                killer.cancel()
        else:
            # One read of everything: a readline() here would buffer later
            # lines that communicate() (which reads the raw pipe) never sees.
            out, err = child.communicate(timeout=timeout)
            first, _, out = out.partition("\n")
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    assert child.returncode == 0 and (mode or out == "") and err == "", (child.returncode, out, err)
    assert str(base) not in first and "/" not in first, "a path reached the state output"
    states = {entry["name"]: entry for entry in json.loads(first)}
    assert list(states) == ["a-api", "b-api", "c-api"], states
    run.elapsed = time.monotonic() - started
    return (states, held) if hold else (states, out) if mode else states


def disabled(states):
    return [states[name].get("disabled") for name in ("a-api", "b-api", "c-api")]


def all_disabled(reason, *args, **kwargs):
    states = run(*args, **kwargs)
    assert disabled(states) == [reason] * 3, (reason, states)
    for entry in states.values():
        assert set(entry) == {"name", "disabled"}, entry


H = digest(helper)
MIXED = manifest([f"endpoint=a-api root={m}/root.der crl={m}/good.crl.der",
                  f"endpoint=b-api root={m}/rsa-root.der crl=-",
                  f"endpoint=c-api root={m}/root.der crl={m}/bad.crl.der"])


@case("ready and per-endpoint refusals (S1, S2)")
def _():
    got = run(helper, H, MIXED)
    assert got["a-api"] == {"name": "a-api", "root_sha256": digest(ROOT), "revocation": {"crl": digest(GOOD_CRL)}}, got
    assert disabled(got)[1:] == ["root_algorithm", "crl_signature"], got
    got = run(helper, H, manifest([f"endpoint=a-api root={m}/weak-root.der crl=-",
                                   f"endpoint=b-api root={m}/missing.der crl=-",
                                   f"endpoint=c-api root={m}/root.der crl={m}/stale.crl.der"]))
    assert disabled(got) == ["root_algorithm", "root_unreadable", "crl_stale"], got
    got = run(helper, H, manifest([f"endpoint=a-api root={m}/root.der crl=-"]))
    assert got["a-api"] == {"name": "a-api", "root_sha256": digest(ROOT), "revocation": "no_revocation"}, got
    assert disabled(got)[1:] == ["not_configured", "not_configured"], got


@case("root validity, invalid roots and malformed CRLs (E6, E7)")
def _():
    got = run(helper, H, manifest([f"endpoint=a-api root={m}/expired-root.der crl=-",
                                   f"endpoint=b-api root={m}/future-root.der crl=-",
                                   f"endpoint=c-api root={m}/leaf.der crl=-"]))
    assert disabled(got) == ["root_validity", "root_validity", "root_invalid"], got
    got = run(helper, H, manifest([f"endpoint=a-api root={m}/garbage.der crl=-",
                                   f"endpoint=b-api root={m}/root.der crl={m}/leaf.der",
                                   f"endpoint=c-api root={m}/root.der crl={m}/missing.crl.der"]))
    assert disabled(got) == ["root_invalid", "crl_algorithm", "crl_unreadable"], got


@case("material custody")
def _():
    (m / "root-link.der").symlink_to(ROOT)
    (m / "crl-link.der").symlink_to(GOOD_CRL)
    place("root-664.der", ROOT, mode=0o664)
    place("root-606.der", ROOT, mode=0o606)
    os.link(place("root-hard.der", ROOT), m / "root-hard-2.der")
    open_dir = private("open-material", mode=0o777)
    place("root.der", ROOT, directory=open_dir)
    place("crl.der", GOOD_CRL, directory=open_dir)
    got = run(helper, H, manifest([f"endpoint=a-api root={m}/root-link.der crl=-",
                                   f"endpoint=b-api root={m}/root.der crl={m}/crl-link.der",
                                   f"endpoint=c-api root={m}/big.der crl=-"]))
    assert disabled(got) == ["root_unreadable", "crl_unreadable", "root_unreadable"], got
    got = run(helper, H, manifest([f"endpoint=a-api root={m}/root-664.der crl=-",
                                   f"endpoint=b-api root={m}/root-606.der crl=-",
                                   f"endpoint=c-api root={m}/root-hard.der crl=-"]))
    assert disabled(got) == ["root_unreadable"] * 3, got
    got = run(helper, H, manifest([f"endpoint=a-api root={open_dir}/root.der crl=-",
                                   f"endpoint=b-api root={m}/root.der crl={open_dir}/crl.der",
                                   f"endpoint=c-api root={m}/root.der crl={m}/good.crl.der"]))
    assert disabled(got) == ["root_unreadable", "crl_unreadable", None], got


@case("malformed or refused trust manifest")
def _():
    a = f"endpoint=a-api root={m}/root.der crl=-"
    b = f"endpoint=b-api root={m}/root.der crl=-"
    good = HEADER + a + "\n"
    assert disabled(run(helper, H, manifest(None, raw=good)))[0] is None
    open_dir = private("open-manifests", mode=0o777)
    link = manifests / "link.txt"
    link.symlink_to(manifest(None, raw=good))
    hard = manifest(None, raw=good)
    os.link(hard, manifests / "hard-2.txt")
    for trust in (manifest(["junk"]), manifest(None, raw=good[:-1]), manifest([b, a]), manifest([a, a]),
                  manifest(["endpoint=z-api root=/x.der crl=-"]),
                  manifest([f"endpoint=a-api root=relative.der crl=-"]),
                  manifest([f"endpoint=a-api root={m}/../material/root.der crl=-"]),
                  manifest([f"endpoint=a-api  root={m}/root.der crl=-"]),
                  manifest([f"endpoint=a-api root={m}/root.der crl=- "]),
                  manifest([f"endpoint=a-api root={m}/root.der"]), manifest([a, ""]),
                  manifest(None, raw="framework.outbound.trust.v2\n" + a + "\n"),
                  manifest(None, raw=HEADER + a + "\r\n"),
                  manifest(None, raw=good, mode=0o620), manifest(None, raw=good, mode=0o602),
                  manifest(None, raw=good, directory=open_dir), link, hard, manifests / "missing.txt"):
        all_disabled("trust_manifest_invalid", helper, H, trust)
    # At most 64 lines: 65 is refused even before names are checked.
    all_disabled("trust_manifest_invalid", helper, H, manifest([a] * 65))


@case("helper digest, custody and snapshot (S6)")
def _():
    all_disabled("helper_refused", helper, "0" * 64, MIXED)
    all_disabled("helper_refused", helper, digest(variant), MIXED)
    all_disabled("helper_refused", bin_dir / "missing", H, MIXED)
    link = bin_dir / "helper-link"
    link.symlink_to(helper)
    all_disabled("helper_refused", link, H, MIXED)
    open_bin = private("open-bin", mode=0o777)
    shutil.copyfile(helper, open_bin / "helper")
    (open_bin / "helper").chmod(0o500)
    all_disabled("helper_refused", open_bin / "helper", H, MIXED)
    writable = bin_dir / "helper-writable"
    shutil.copyfile(helper, writable)
    writable.chmod(0o720)
    all_disabled("helper_refused", writable, H, MIXED)
    # The work directory must be private, with trusted ancestors.
    all_disabled("helper_refused", helper, H, MIXED, work_directory=private("work-open", mode=0o770))
    nested = private("group-writable", mode=0o775) / "work"
    nested.mkdir(mode=0o700)
    all_disabled("helper_refused", helper, H, MIXED, work_directory=nested)
    all_disabled("helper_refused", helper, H, MIXED, work_directory=base / "missing-work")


@case("self-check fails closed (test build without ML-KEM-768)")
def _():
    all_disabled("profile_unavailable", variant, digest(variant), MIXED)


@case("no settings")
def _():
    all_disabled("not_configured", "-", "-", MIXED)


@case("snapshot is private, in memory material is pinned, snapshot removed (S1, S6)")
def _():
    trust = manifest([f"endpoint=a-api root={m}/swap-root.der crl={m}/swap.crl.der"])
    root_before = place("swap-root.der", ROOT)
    crl_before = place("swap.crl.der", GOOD_CRL)
    expected = [digest(root_before), digest(crl_before)]
    seen = {}

    def inspect():
        snapshots = list(work.glob("fw-outbound-helper-*"))
        seen["snapshots"] = [(oct(s.stat().st_mode & 0o777), oct((s / "helper").stat().st_mode & 0o777),
                              digest(s / "helper") == H, sorted(p.name for p in s.iterdir())) for s in snapshots]
        # Swap both files on disk while the process runs: nothing is reloaded.
        place("swap-root.der", m / "weak-root.der")
        place("swap.crl.der", m / "stale.crl.der")

    states, held = run(helper, H, trust, hold=inspect)
    assert states["a-api"]["root_sha256"] == expected[0], states
    assert held == {"a-api": expected}, held
    assert seen["snapshots"] == [("0o700", "0o500", True, ["helper"])], seen
    assert not list(work.glob("fw-outbound-helper-*")), "snapshot left behind"


def fake_helper(name, self_check, check_material):
    """A stand-in helper (a shell script, accepted by its own digest) that
    records the path it was started from and its pid."""
    path = bin_dir / name
    path.write_text("#!/bin/sh\n"
                    f'echo "$0" > {record}/{name}.argv0\n'
                    'case "$1" in\n'
                    f"  --self-check) {self_check} ;;\n"
                    f"  --check-material) {check_material} ;;\n"
                    "esac\n")
    path.chmod(0o500)
    return path


def gone(pid_file):
    pid = int(Path(pid_file).read_text())
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


@case("material answers are mapped exhaustively (E7)")
def _():
    trust = manifest([f"endpoint=a-api root={m}/root.der crl=-"])
    for label, script in (
            ("unknown label", '/bin/cat > /dev/null; echo "MATERIAL_REFUSED brand_new_reason"; exit 1'),
            ("ok with failure status", "/bin/cat > /dev/null; echo MATERIAL_OK; exit 1"),
            ("refusal with success status", "/bin/cat > /dev/null; echo MATERIAL_REFUSED root_algorithm; exit 0"),
            ("two lines", "/bin/cat > /dev/null; echo MATERIAL_OK; echo MATERIAL_OK; exit 0"),
            ("no newline", "/bin/cat > /dev/null; printf MATERIAL_OK; exit 0"),
            ("silent", "/bin/cat > /dev/null; exit 0")):
        fake = fake_helper("answer", "echo PROFILE_READY", script)
        got = run(fake, digest(fake), trust)
        assert disabled(got) == ["helper_refused", "not_configured", "not_configured"], (label, got)
        fake.unlink()
    # A real refusal label is mapped (the control for the cases above).
    # The self-check needs both the fixed line and a success status.
    for label, script in (("ready with failure status", "echo PROFILE_READY; exit 1"),
                          ("ready twice", "echo PROFILE_READY; echo PROFILE_READY"),
                          ("ready without newline", "printf PROFILE_READY")):
        fake = fake_helper("answer", script, "/bin/cat > /dev/null; echo MATERIAL_OK")
        all_disabled("profile_unavailable", fake, digest(fake), trust)
        fake.unlink()
    fake = fake_helper("answer", "echo PROFILE_READY",
                       '/bin/cat > /dev/null; echo "MATERIAL_REFUSED root_validity"; exit 1')
    assert disabled(run(fake, digest(fake), trust))[0] == "root_validity"
    assert (record / "answer.argv0").read_text().strip().startswith(str(work / "fw-outbound-helper-")), \
        "a helper ran from outside its snapshot"
    fake.unlink()


@case("every helper run has a deadline; the helper is killed and reaped")
def _():
    trust = manifest([f"endpoint=a-api root={m}/root.der crl=-"])
    hang = f"echo $$ > {record}/pid; exec /bin/sleep 600"
    for name, self_check, check, expected in (
            ("hang-material", "echo PROFILE_READY", hang, ["helper_refused"] * 3),
            ("hang-self-check", hang, "/bin/cat > /dev/null; echo MATERIAL_OK", ["profile_unavailable"] * 3)):
        (record / "pid").unlink(missing_ok=True)
        fake = fake_helper(name, self_check, check)
        checked = {}
        states, _ = run(fake, digest(fake), trust, hold=lambda: checked.update(gone=gone(record / "pid")))
        assert disabled(states) == expected, (name, states)
        assert checked["gone"], (name, "helper still running or not reaped after its deadline")
        assert 4.0 < run.elapsed < 20, (name, run.elapsed)
        fake.unlink()


@case("the first helper deadline stops startup; no further helper run (E8, U-3)")
def _():
    trust = manifest([f"endpoint=a-api root={m}/root.der crl=-", f"endpoint=b-api root={m}/root.der crl=-",
                      f"endpoint=c-api root={m}/root.der crl=-"])
    runs = record / "runs"
    runs.unlink(missing_ok=True)
    fake = fake_helper("hang-each", "echo PROFILE_READY", f"echo run >> {runs}; exec /bin/sleep 600")
    states = run(fake, digest(fake), trust)
    assert disabled(states) == ["helper_refused"] * 3, states
    assert runs.read_text() == "run\n", ("further helper runs after the first deadline", runs.read_text())
    assert 4.0 < run.elapsed < 9.0, run.elapsed
    fake.unlink()


@case("a helper run ends when the helper does, not when its stderr closes (E9)")
def _():
    # The self-check answers and exits, but leaves a child that holds only its
    # stderr. Startup discards stderr through a real descriptor, so nothing
    # waits for that child.
    trust = manifest([f"endpoint=a-api root={m}/root.der crl=-"])
    fake = fake_helper("leaves-child", "/bin/sleep 12 <&- >&- & echo PROFILE_READY",
                       "/bin/cat > /dev/null; echo MATERIAL_OK")
    states = run(fake, digest(fake), trust)
    assert states["a-api"].get("root_sha256") == digest(ROOT), states
    assert run.elapsed < 4.0, run.elapsed
    fake.unlink()


@case("the snapshot is removed when the callback raises (E8)")
def _():
    trust = manifest([f"endpoint=a-api root={m}/root.der crl=-"])
    states, rest = run(helper, H, trust, mode="raise")
    assert states["a-api"].get("root_sha256") == digest(ROOT) and rest == "raised\n", (states, rest)
    assert not list(work.glob("fw-outbound-helper-*")), "snapshot left behind after the callback raised"


@case("a snapshot that cannot be removed is reported, not ignored (E8)")
def _():
    trust = manifest([f"endpoint=a-api root={m}/root.der crl=-"])
    states, rest = run(helper, H, trust, mode="litter")
    left = [sorted(p.name for p in d.iterdir()) for d in work.glob("fw-outbound-helper-*")]
    for directory in work.glob("fw-outbound-helper-*"):
        shutil.rmtree(directory)
    assert rest == "cleanup_failed\n", rest
    # The executable itself was removed; only the planted file kept the directory.
    assert left == [["litter"]], left


pki.close()
leftover = list(work.glob("fw-outbound-helper-*"))
shutil.rmtree(base)
assert not leftover, leftover
assert not failures, failures
print("startup states verified")
