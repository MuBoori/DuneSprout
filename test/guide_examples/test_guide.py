"""Every OCaml example of docs/test-clients.md is compiled source of this directory, and runs.

    test_guide.py GUIDE CHECKER GUARD CALLS RUNS SUBMISSIONS REAL_PROGRAM FIXTURE

An example counts as the same when its lines are consecutive lines of one source; indentation may differ, because
the examples stand inside a function there. The application modules must be ordinary code for the policy checker,
which refuses the tests that name a double."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

guide, checker, guard, calls, runs, submissions, real, fixture = (Path(arg).resolve() for arg in sys.argv[1:])
HERE = Path(__file__).resolve().parent
BUILD = HERE.parents[1]


def lines(text):
    return [line.strip() for line in text.splitlines() if line.strip()]


def missing(text, sources):
    """The first line of each example that is in no source."""
    examples = [lines(block) for block in re.findall(r"^```ocaml\n(.*?)^```$", text, re.M | re.S)]
    assert examples, "no example was found"
    absent = [example[0] for example in examples if not any(
        source[at:at + len(example)] == example for source in sources for at in range(len(source)))]
    return absent, len(examples)


sources = [lines(path.read_text()) for path in sorted(HERE.glob("*.ml"))]
text = guide.read_text()
absent, count = missing(text, sources)
assert not absent, ("examples that no compiled source has", absent)
# The comparison can fail: one changed word in one example is seen.
for word in ("Fake.Connect_fails", "P.Error.Overloaded", "Queue_submission.Accepted", "settings_of_environment"):
    changed = text.replace(word, word + "_x", 1)
    assert changed != text and len(missing(changed, sources)[0]) == 1, word
fences = {kind for kind in re.findall(r"^```(\w*)$", text, re.M)}
assert fences <= {"", "ocaml", "sh", "text"}, ("an example of another kind", fences)

for unit, root in (("billing", "Framework_outbound"), ("thumbnail", "Framework_process")):
    artifact = HERE / f".guide_application.objs/byte/{unit}.cmt"
    subprocess.run([checker, "--build-root", BUILD, "--allow-root", root, artifact], check=True, timeout=60)
[test] = HERE.glob(".test_calls.eobjs/byte/*est_calls.cmt")
denied = subprocess.run([checker, "--build-root", BUILD, "--allow-root", "Framework_outbound", "--allow-root", "Billing",
                         test], capture_output=True, text=True, timeout=60)
assert denied.returncode == 1 and "restricted-module: Framework_outbound_fake" in denied.stderr, denied.stderr

BACKEND = {name: value for name, value in os.environ.items() if name == "EIO_BACKEND"}
for program in (calls, runs, submissions):
    subprocess.run([program], env={"FRAMEWORK_ENV": "test", **BACKEND}, check=True, timeout=60)

# What the operator's side needs for a real program: a guard, a private directory and the program file.
with tempfile.TemporaryDirectory(prefix="fw-guide-") as directory:
    base = Path(directory).resolve()
    work = base / "work"
    work.mkdir(mode=0o700)
    program, installed, listed = base / "fixture-thumbnail", base / "framework-process-guard", base / "programs"
    for source, target in ((fixture, program), (guard, installed)):
        shutil.copyfile(source, target)
        target.chmod(0o500)
    digest = hashlib.sha256(program.read_bytes()).hexdigest()
    listed.write_text(f"framework.process.programs.v1\nprogram=thumbnail path={program} sha256={digest}\n")
    listed.chmod(0o600)
    subprocess.run([real], check=True, timeout=60, env={
        "FRAMEWORK_ENV": "test", "FRAMEWORK_PROCESS_GUARD": str(installed),
        "FRAMEWORK_PROCESS_WORK_DIRECTORY": str(work), "FRAMEWORK_PROCESS_PROGRAM_FILE": str(listed), **BACKEND})
    assert not list(work.iterdir()), "the runner left something behind"
print(f"{count} examples of the guide are compiled source, and all of them ran.")
