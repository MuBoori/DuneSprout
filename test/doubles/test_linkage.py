"""No production executable links a test double or a test seam.

    test_linkage.py CONTROL... -- EXECUTABLE...

The judgement is made on the built executables: the entry symbol of each OCaml module that is in them. A CONTROL is a
test program that links a double on purpose, so the search is shown to find one. The dune files are read only to see
that no executable outside test/ is missing from the arguments."""
import os
from pathlib import Path
import re
import subprocess
import sys

SOURCE = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[2])
BUILD = Path(__file__).resolve().parents[2]
DOUBLES = {"Framework_scripted", "Framework_outbound_fake", "Framework_process_fake"}
SEAMS = {"Framework_outbound_testing", "Framework_process_testing"}
# As in test/test_package_inventory.py.
ENTRY = re.compile(r"(?:^|\s)_?caml([A-Za-z0-9_]+?)(?:\$entry|__entry|\.entry)$")
TOKEN = re.compile(r';[^\n]*|"(?:[^"\\]|\\.)*"|[()]|[^\s()";]+')


def units(path):
    listing = subprocess.check_output(["nm", "-g", path], text=True, timeout=60)
    found = {match.group(1) for line in listing.splitlines()
             if not re.search(r"\sU\s", line) if (match := ENTRY.search(line))}
    assert "Std_exit" in found, f"{path}: its modules cannot be read"
    return found


def stanzas(text):
    top, stack = [], []
    for token in TOKEN.findall(text):
        if token.startswith(";"):
            continue
        if token == "(":
            stack.append([])
        elif token == ")":
            done = stack.pop()
            (stack[-1] if stack else top).append(done)
        else:
            assert stack, f"not a stanza: {token}"
            stack[-1].append(token)
    assert not stack
    return top


def declared():
    """Every executable that a dune file outside test/ builds, as its path from the root."""
    names = set()
    for directory, below, files in os.walk(SOURCE):
        here = Path(directory).relative_to(SOURCE)
        below[:] = [name for name in below if not name.startswith((".", "_")) and here / name != Path("test")]
        if "dune" in files:
            for stanza in stanzas((SOURCE / here / "dune").read_text()):
                assert stanza[0] not in ("dynamic_include", "include", "subdir", "test", "tests"), (here, stanza[0])
                if stanza[0] in ("executable", "executables"):
                    [chosen] = [field[1:] for field in stanza[1:] if field[0] in ("name", "names")]
                    names |= {str(here / f"{name}.exe") for name in chosen}
    return names


split = sys.argv.index("--")
controls, executables = sys.argv[1:split], sys.argv[split + 1:]
linked = [units(control) & DOUBLES for control in controls]
assert set().union(*linked) == DOUBLES, ("the search does not find a double", linked)
judged = {str(Path(path).resolve().relative_to(BUILD)): path for path in executables}
expected = declared()
assert expected, "no executable was found"
assert set(judged) == expected, ("missing here or unknown", sorted(set(judged) ^ expected))
faults = {name: sorted(found) for name, path in judged.items() if (found := units(path) & (DOUBLES | SEAMS))}
assert not faults, ("a production executable links a test double or a test seam", faults)
print(f"{len(judged)} executables outside test/ link no test double and no test seam.")
