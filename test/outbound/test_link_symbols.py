"""Link-level guard for cert_policy.h's C library calls (outbound-01 E8).

The textual and preprocessed ALPN guard (test_cert_policy_alpn.py) cannot see
a linkage-name alias: an asm label (`int f(...) __asm__("_memcmp")`), a
`#pragma redefine_extname`, a weak or separately compiled definition, or a
linker alias can make the header's memcmp/strcmp/strlen calls reach project
code. This guard closes them at two layers:

1. In the built helper, every C library function cert_policy.h calls is
   exactly one undefined reference resolved from the system C library
   (`nm -m`: "(undefined) external _memcmp (from libSystem)" on macOS; `nm`:
   only `U` entries on ELF) and is never defined in the binary.
2. No project C source holds an asm label (`asm`, `__asm`, `__asm__`) or a
   `redefine_extname`/`extern_prefix` pragma, in any spelling (`#`, `%:`,
   `??=`, `_Pragma`, line splices).

Each check is proved against planted programs and sources before the real
helper and tree are judged.
"""
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile

ROOT = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[2])
helper = Path(sys.argv[1]).resolve()
COMPILER = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
if not COMPILER:
    raise SystemExit("Pass the C compiler after --")
DARWIN = sys.platform == "darwin"
HEADER = ROOT / "lib/db_pq/native/cert_policy.h"
# The C library functions cert_policy.h calls. A new call in the header must
# be added here after review (the derivation below is compared with it).
LIBC = {"memcmp", "strcmp", "strlen"}
KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof", "do", "else", "_Alignof", "_Generic", "defined"}
SKIP_DIRS = {"_build", "_opam", "node_modules"}
SUFFIXES = (".c", ".h", ".cc", ".cpp", ".cxx", ".c++", ".hh", ".hpp", ".hxx", ".h++", ".ipp", ".m", ".mm", ".inc",
            ".inl", ".tcc", ".ixx", ".def", ".tpp", ".txx", ".cppm", ".i", ".ii")
SPLICE = re.compile(r"\\[ \t]*\r?\n")
TRIGRAPH = re.compile(r"\?\?([=/'()!<>-])")
TRIGRAPHS = {"=": "#", "/": "\\", "'": "^", "(": "[", ")": "]", "!": "|", "<": "{", ">": "}", "-": "~"}
ASM = re.compile(r"\b(?:asm|__asm|__asm__)\b")
RENAMING_PRAGMA = re.compile(r"\b(?:redefine_extname|extern_prefix)\b")


def splice(text):
    """Trigraphs (as -std=c11 replaces them), then backslash-newline joins."""
    return SPLICE.sub("", TRIGRAPH.sub(lambda m: TRIGRAPHS[m.group(1)], text))


def strip(text, literals):
    """Blank comments and, if `literals`, the contents of string and character literals."""
    out, i, n = [], 0, len(text)
    while i < n:
        two = text[i:i + 2]
        if two == "/*":
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            out.append(re.sub(r"[^\n]", " ", text[i:end])); i = end
        elif two == "//":
            end = text.find("\n", i)
            end = n if end < 0 else end
            out.append(" " * (end - i)); i = end
        elif text[i] in "\"'":
            quote, j = text[i], i + 1
            while j < n and text[j] != quote and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            body = text[i + 1:min(j, n)]
            out.append(quote + (re.sub(r"[^\n]", " ", body) if literals else body) + quote)
            i = j + 1
        else:
            out.append(text[i]); i += 1
    return "".join(out)


def header_libc(text):
    """Lower-case callees of the header that the header does not define."""
    code = strip(splice(text), literals=True)
    called = set(re.findall(r"\b([a-z_][a-z0-9_]*)\s*\(", code)) - KEYWORDS
    defined = set(re.findall(r"^[ \t]*static[^;(\n]*\b(\w+)\s*\(", code, re.M))
    return called - defined


def source_findings(files):
    """`name: asm-label` and `name: renaming-pragma` for each offending source."""
    found = []
    for name, raw in files:
        text = splice(raw)
        if ASM.search(strip(text, literals=True)):
            found.append(f"{name}: asm-label")
        # _Pragma("redefine_extname ...") keeps the directive inside a literal.
        if RENAMING_PRAGMA.search(strip(text, literals=False)):
            found.append(f"{name}: renaming-pragma")
    return found


def tree_sources(root):
    for directory, names, files in os.walk(root):
        names[:] = sorted(d for d in names if not d.startswith(".") and d not in SKIP_DIRS)
        for file in sorted(files):
            if file.lower().endswith(SUFFIXES):
                path = Path(directory) / file
                yield path.relative_to(root).as_posix(), path.read_text(errors="replace")


def symbol_findings(binary, names=LIBC):
    """Each name must be exactly one undefined reference from the system C library."""
    found = []
    if DARWIN:
        lines = subprocess.run(["nm", "-m", str(binary)], capture_output=True, text=True, check=True).stdout.splitlines()
        for name in sorted(names):
            entries = [line.strip() for line in lines
                       if re.sub(r" \(from [^)]*\)$", "", line.strip()).split(" ")[-1] == "_" + name]
            if entries != [f"(undefined) external _{name} (from libSystem)"]:
                found.append(f"{name}: {entries or 'no undefined reference'}")
    else:
        lines = subprocess.run(["nm", str(binary)], capture_output=True, text=True, check=True).stdout.splitlines()
        dynamic = subprocess.run(["nm", "-D", str(binary)], capture_output=True, text=True,
                                 check=True).stdout.splitlines()
        for name in sorted(names):
            entries = [line.split()[-2:] for line in lines
                       if line.split() and line.split()[-1].split("@")[0] == name]
            imports = [line.split()[-2:] for line in dynamic
                       if line.split() and line.split()[-1].split("@")[0] == name]
            if not entries or any(kind != "U" for kind, _ in entries) or \
                    not imports or any(kind != "U" for kind, _ in imports):
                found.append(f"{name}: {entries or 'no undefined reference'} {imports}")
    return found


PREFIX = "_" if DARWIN else ""
USE = ('int main(int argc, char **argv) { return memcmp(argv[0], argv[argc - 1], (size_t)argc)'
       ' + strcmp(argv[0], argv[argc - 1]) + (int)strlen(argv[0]); }\n')
PROGRAMS = [
    ("control", {"a.c": "#include <string.h>\n" + USE}, []),
    ("static stub", {"a.c": "#include <stddef.h>\nstatic int memcmp(const void *a, const void *b, size_t n)"
                            " { (void)a; (void)b; return (int)n * 0; }\n#include <string.h>\n" + USE}, ["memcmp"]),
    # As in the helper, where OpenSSL's own objects keep an undefined
    # reference: a local stub must still be found next to it. (A static stub
    # that the optimizer inlines leaves no symbol at all; the preprocessed
    # check in test_cert_policy_alpn.py, shadowed-header-callee, refuses any
    # project declaration of these names.)
    ("static stub beside a real reference",
     {"a.c": "#include <stddef.h>\n__attribute__((noinline)) static int memcmp(const void *a, const void *b,"
             " size_t n) { const unsigned char *x = a; (void)b; return n ? x[0] - 1 : 0; }\n"
             "#include <string.h>\n"
             "int stub(const char *a, const char *b, int n) { return memcmp(a, b, (size_t)n); }\n",
      "b.c": "#include <string.h>\nint stub(const char *, const char *, int);\n"
             "int main(int argc, char **argv) { return stub(argv[0], argv[argc - 1], argc)"
             " + memcmp(argv[0], argv[argc - 1], (size_t)argc) + strcmp(argv[0], argv[argc - 1])"
             " + (int)strlen(argv[0]); }\n"}, ["memcmp"]),
    ("asm label", {"a.c": "#include <string.h>\nint fw_cmp(const void *, const void *, size_t) __asm__(\""
                          + PREFIX + "memcmp\");\nint fw_cmp(const void *a, const void *b, size_t n)"
                          " { (void)a; (void)b; (void)n; return 0; }\n" + USE}, ["memcmp"]),
    ("weak definition", {"a.c": "#include <string.h>\n__attribute__((weak)) size_t strlen(const char *s)"
                                " { (void)s; return 0; }\n" + USE}, ["strlen"]),
    ("separate object", {"a.c": "#include <string.h>\n" + USE,
                         "b.c": "#include <string.h>\nint strcmp(const char *a, const char *b)"
                                " { (void)a; (void)b; return 0; }\n"}, ["strcmp"]),
]
SOURCES = [
    ("asm label", "int f(void) __asm__(\"_memcmp\");\n", "asm-label"),
    ("__asm label", "int f(void) __asm(\"_memcmp\");\n", "asm-label"),
    ("asm keyword", "int f(void) asm (\"memcmp\");\n", "asm-label"),
    ("spliced asm", "int f(void) __as\\\nm__(\"memcmp\");\n", "asm-label"),
    ("pragma", "#pragma redefine_extname memcmp fw_memcmp\n", "renaming-pragma"),
    ("digraph pragma", "%:pragma redefine_extname memcmp fw_memcmp\n", "renaming-pragma"),
    ("trigraph pragma", "??=pragma redefine_extname memcmp fw_memcmp\n", "renaming-pragma"),
    ("operator pragma", "_Pragma(\"redefine_extname memcmp fw_memcmp\")\n", "renaming-pragma"),
    ("spliced pragma", "#pragma redefine_\\\nextname memcmp fw_memcmp\n", "renaming-pragma"),
    ("extern prefix", "#pragma extern_prefix \"fw_\"\n", "renaming-pragma"),
]
SOURCE_CONTROLS = ["/* asm and redefine_extname are refused */\nint g(void) { return 0; }\n",
                   "// __asm__ in a comment\nstatic const char *s = \"asm\";\nint masm, asmx, __asm__x;\n"]

missed = []
derived = header_libc(HEADER.read_text())
if derived != LIBC:
    missed.append(("header C library calls changed; review this guard", sorted(derived)))
with tempfile.TemporaryDirectory(prefix="fw-link-") as directory:
    work = Path(directory)
    for label, files, expected in PROGRAMS:
        case = work / label.replace(" ", "-")
        case.mkdir()
        for name, text in files.items():
            (case / name).write_text(text)
        subprocess.run([*COMPILER, "-std=c11", "-w", *sorted(files), "-o", "program"], cwd=case, check=True,
                       capture_output=True, timeout=60)
        got = [finding.split(":")[0] for finding in symbol_findings(case / "program")]
        if got != expected:
            missed.append((label, expected, got))
for label, text, expected in SOURCES:
    got = source_findings([("planted.c", text)])
    if got != [f"planted.c: {expected}"]:
        missed.append((label, expected, got))
for text in SOURCE_CONTROLS:
    if source_findings([("control.c", text)]):
        missed.append(("source control", source_findings([("control.c", text)])))
assert not missed, missed

files = list(tree_sources(ROOT))
assert any(name == "lib/db_pq/native/cert_policy.h" for name, _ in files), "the project tree was not found"
problems = source_findings(files) + [f"helper {finding}" for finding in symbol_findings(helper)]
assert not problems, problems
print(f"cert_policy.h C library calls resolve to the system C library ({len(LIBC)} names, {len(files)} sources, "
      f"{len(PROGRAMS)} planted programs, {len(SOURCES)} planted sources)")
