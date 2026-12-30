"""The built guard can start a program in one way only (outbound-02 Task 3).

    test_guard_symbols.py GUARD SOURCE -- CC...

`nm` lists the names in the binary, and two rules judge them:

1. Imports. No undefined name that looks like a way to start a program, or to
   find a function that does, is allowed except execve on macOS, and syscall on
   Linux, where the source may name one system call only.
2. Definitions. The guard's own functions may have any name but those of the C
   library's starters, whatever their binding. This refuses a local `system`
   and a statically linked C library, which defines all of them.

A stripped binary would hide its definitions, so a local function that no
compiler can inline must be listed.

Planted programs prove both rules first. Asm labels and renaming pragmas, which
could hide a name, are refused for the whole tree by
test/outbound/test_link_symbols.py.
"""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

guard, source = Path(sys.argv[1]), Path(sys.argv[2])
COMPILER = sys.argv[sys.argv.index("--") + 1:]
DARWIN = sys.platform == "darwin"
IMPORTS = re.compile(r"exec|spawn|system|popen|wordexp|dlopen|dlmopen|dlv?sym|^syscall$")
# With the prefixes that C libraries give their internal copies.
DEFINITIONS = re.compile(r"^_*(?:(?:libc|IO|GI|new|do)_+)*"
                         r"(?:system|popen|exec[lv]p?e?|execvP|execvpex|fexecve|execveat|posix_spawnp?|spawni|wordexp"
                         r"|dlopen|dlmopen|dlv?sym|syscall)$")
ALLOWED = {"import execve"} if DARWIN else {"import syscall"}


def names(binary):
    return subprocess.run(["nm", str(binary)], capture_output=True, text=True, check=True).stdout


def starters(binary):
    """`import NAME` and `defined NAME` for every name that the rules match."""
    found = set()
    for line in names(binary).splitlines():
        fields = line.split()
        if len(fields) < 2:
            continue
        kind, name = fields[-2:]
        # Without a symbol version, and without the suffix of a compiler's copy (system.constprop.0).
        name = name.split("@")[0]
        name = name[1:] if DARWIN and name.startswith("_") else name
        if kind in ("U", "w", "v"):
            if IMPORTS.search(name):
                found.add(f"import {name}")
        elif DEFINITIONS.search(name.split(".")[0]):
            found.add(f"defined {name.split('.')[0]}")
    return found


HEADERS = "".join(f"#include <{name}.h>\n" for name in ("dlfcn", "spawn", "stdio", "stdlib", "unistd"))
IMPORTED = {
    "system": 'return system("true");', "popen": 'return popen("true", "r") == 0;',
    "execvp": 'return execvp("true", argv);', "execlp": 'return execlp("true", "true", (char *)0);',
    "execv": 'return execv("/bin/true", argv);',
    "posix_spawnp": 'return posix_spawnp(0, "true", 0, 0, argv, argv);',
    "posix_spawn": 'return posix_spawn(0, "/bin/true", 0, 0, argv, argv);',
    "dlsym": 'return dlsym(0, "system") != 0;',
}
# Without headers: they declare the same names differently.
OWN = "int getpid(void);\n%s int %s(const char *a) { return getpid() == (int)a[0]; }\n" \
      "int main(int argc, char **argv) { return %s(argv[argc - 1]); }\n"
KEPT = "__attribute__((noinline, used)) static"
PLANTED = [("control", HEADERS + "int main(void) { return getpid() == 0; }\n", set())]
PLANTED += [(name, HEADERS + f"int main(int argc, char **argv) {{ (void)argc; {body} }}\n", {f"import {name}"})
            for name, body in IMPORTED.items()]
# Names of our own that only resemble a starter, as in guard.c.
PLANTED += [(f"own {name}", OWN % (KEPT, name, name), set()) for name in ("close_on_exec", "execute", "file_system")]
PLANTED += [(f"local {name}", OWN % (KEPT, name, name), {f"defined {name}"})
            for name in ("system", "execvp", "syscall", "__libc_system")]
PLANTED += [("global system", OWN % ("__attribute__((noinline))", "system", "system"), {"defined system"})]

static = "not checked: macOS has no static C library"
with tempfile.TemporaryDirectory(prefix="fw-guard-link-") as directory:
    file, program = Path(directory) / "a.c", Path(directory) / "a.out"

    def link(text, *flags):
        file.write_text(text)
        program.unlink(missing_ok=True)
        return subprocess.run([*COMPILER, "-std=c11", "-D_GNU_SOURCE", "-w", file, "-o", program, *flags],
                              capture_output=True, text=True, timeout=60)

    for name, text, expected in PLANTED:
        linked = link(text, *([] if DARWIN else ["-ldl"]))
        assert linked.returncode == 0, (name, linked.stderr)
        assert starters(program) == expected, (name, starters(program), "expected", expected)
    if not DARWIN:
        # The same binary as the allowed one, but with the C library inside.
        text = HEADERS + "int main(void) { return syscall(-1) == 0 || system(0); }\n"
        if link(text, "-static").returncode == 0:
            found = starters(program)
            assert "import syscall" not in found and {"defined syscall", "defined system"} <= found, ("static", found)
            static = "refused"
        else:
            static = "not checked: no static C library is installed"

found = starters(guard)
assert found == ALLOWED, ("the guard", found)
# The guard's signal handler: its address is taken.
assert re.search(r" t _?child_ended$", names(guard), re.M), "the guard's own names are missing: is it stripped?"
calls = set(re.findall(r"\b(?:SYS|__NR)_\w+", source.read_text()))
assert calls == {"SYS_execveat"}, ("system calls by number", calls)
print(f"the guard's only way to start a program is {' '.join(ALLOWED)} ({len(PLANTED)} planted programs; "
      f"a static one: {static})")
