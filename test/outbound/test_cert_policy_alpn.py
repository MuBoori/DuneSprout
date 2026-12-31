"""ALPN parameterization of cert_policy.h (outbound-01 Task 1)."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[2])
sys.path.insert(0, str(ROOT / "test/pq_postgres"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from pki_fixture import issue  # noqa: E402
from build_c import resolve_prefix  # noqa: E402

exe = Path(sys.argv[1]).resolve()
# Same prefix logic as the compile step in build_c.py.
OPENSSL_PREFIX = resolve_prefix(sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] != "--" else "")
openssl = OPENSSL_PREFIX / "bin/openssl"
# The reviewed C compiler and its flags (dune's %{cc}), after "--".
COMPILER = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
if not COMPILER:
    raise SystemExit("Pass the C compiler after --")
if not (openssl.is_file() and os.access(openssl, os.X_OK)):
    raise SystemExit(f"Missing the pinned OpenSSL binary {openssl}; set FRAMEWORK_OPENSSL_PREFIX "
                     "to the absolute pinned OpenSSL prefix")

# Every selected value completes the handshake; only an exact match for the
# expected protocol is accepted. Prefixes and extensions of either protocol
# are rejected by both negotiated_parameters_for and negotiated_profile_for.
REJECTED = "parameters_pg=0 parameters_http=0 profile_pg=0 profile_http=0\n"
EXPECTED = (
    "postgresql handshake=1 parameters_pg=1 parameters_http=0 profile_pg=1 profile_http=0\n"
    "http handshake=1 parameters_pg=0 parameters_http=1 profile_pg=0 profile_http=1\n"
    "none handshake=1 " + REJECTED
    + "postgres handshake=1 " + REJECTED
    + "postgresqlx handshake=1 " + REJECTED
    + "http/1 handshake=1 " + REJECTED
    + "http/1.10 handshake=1 " + REJECTED)

with tempfile.TemporaryDirectory(prefix="fw-alpn-") as directory:
    work = Path(directory)
    env = {"PATH": os.defpath, "LC_ALL": "C", "OPENSSL_CONF": "/dev/null"}

    def ssl(*args):
        subprocess.run([openssl, *args], cwd=work, env=env, check=True, timeout=10,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    issue(work, ssl, "root", "root")
    issue(work, ssl, "server", "db.test", "root", "serverAuth", dns="db.test")
    result = subprocess.run([exe, work], capture_output=True, text=True, timeout=20, env=env)
    assert result.returncode == 0 and result.stdout == EXPECTED, (result.stdout, result.stderr)

# Static guard over every C source and header in the tree. Any file that names
# negotiated_parameters[_for] or negotiated_profile[_for] must include
# cert_policy.h directly, and every such name must be a direct call whose last
# argument is exactly the protocol that file is allowed to require.
HEADER = "lib/db_pq/native/cert_policy.h"
TEST_CALLER = "test/outbound/cert_policy_alpn.c"
POSTGRESQL_CALLERS = {"lib/db_pq/native/profile.c", "lib/db_pq/native/mutual.c",
                      "lib/db_pq_server/server_guard.c", "test/pq_postgres/server_guard.c"}
# The installed helper and the uninstalled loopback peer must both require
# HTTP/1.1. Every other caller is still checked against PostgreSQL.
HTTP_ALLOWED = {"lib/outbound_pq/native/client.c", "test/http_pq/controlled_client.c"}
SKIP_DIRS = {"_build", "_opam", "node_modules"}
# C, C++ and Objective-C translation units and headers, and included fragments,
# matched case-insensitively (`.C` and `.H` are C++ on case-sensitive systems).
SUFFIXES = (".c", ".h", ".cc", ".cpp", ".cxx", ".c++", ".hh", ".hpp", ".hxx", ".h++", ".ipp", ".m", ".mm", ".inc",
            ".inl", ".tcc", ".ixx", ".def", ".tpp", ".txx", ".cppm", ".i", ".ii")
# A directive starts with `#` or its digraph `%:` (the trigraph `??=` is
# replaced before scanning).
# Form feed and vertical tab are white space inside a directive too (E7).
INCLUDE = re.compile(r'^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:include_next|include|import)[ \t\f\v]*[<"](?:[^">\n]*/)?'
                     r'cert_policy\.h[">]', re.M)
QUOTED_INCLUDE = re.compile(r'^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:include_next|include|import)[ \t\f\v]*"([^"\n]*)"', re.M)
ANGLE_INCLUDE = re.compile(r'^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:include_next|include|import)[ \t\f\v]*<([^>\n]*)>', re.M)
# An include whose operand is not a literal "..." or <...> is computed by macro
# expansion and could name any file (E7).
COMPUTED_INCLUDE = re.compile(r'^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:include_next|include|import)\b(?![ \t\f\v]*[<"])', re.M)
NAME = re.compile(r"\bnegotiated_(?:profile|parameters)(?:_for)?\b")
CALL = re.compile(r"\bnegotiated_(?:profile|parameters)(_for)?\s*\(")
# Only cert_policy.h may define or undefine the two protocol macros.
ALPN_MACRO = re.compile(r"^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:define|undef)[ \t\f\v]+FW_ALPN_(?:POSTGRESQL|HTTP_1_1)\b", re.M)
SPLICE = re.compile(r"\\[ \t]*\r?\n")
TRIGRAPH = re.compile(r"\?\?([=/'()!<>-])")
TRIGRAPHS = {"=": "#", "/": "\\", "'": "^", "(": "[", ")": "]", "!": "|", "<": "{", ">": "}", "-": "~"}


def splice(text):
    """Translation phases 1 and 2: replace trigraphs (as -std=c11 does), then
    join backslash-newline continuations, before any scan."""
    return SPLICE.sub("", TRIGRAPH.sub(lambda m: TRIGRAPHS[m.group(1)], text))


def scanned(name):
    return name.lower().endswith(SUFFIXES)


def strip(text, literals=True):
    """Blank comments (and, if literals, string/char contents), keeping offsets."""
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
            j = min(j, n)
            closed = j < n and text[j] == quote
            body = text[i + 1:j]
            out.append(quote + (re.sub(r"[^\n]", " ", body) if literals else body) + (quote if closed else ""))
            i = j + 1 if closed else j
        else:
            out.append(text[i]); i += 1
    return "".join(out)


def calls(text):
    """Each call as (has _for suffix, top-level arguments); parentheses may nest."""
    found = []
    for match in CALL.finditer(text):
        depth, args, start, i = 1, [], match.end(), match.end()
        while depth:
            if i >= len(text):
                return None
            ch = text[i]
            if ch in "([{":
                depth += 1
            elif ch in ")]}":
                depth -= 1
            elif ch == "," and depth == 1:
                args.append(text[start:i].strip()); start = i + 1
            i += 1
        args.append(text[start:i - 1].strip())
        found.append((match.group(1) == "_for", args))
    return found


def sources(root):
    for directory, names, files in os.walk(root):
        names[:] = sorted(d for d in names if not d.startswith(".") and d not in SKIP_DIRS)
        for name in sorted(files):
            if scanned(name):
                path = Path(directory) / name
                yield path.relative_to(root).as_posix(), splice(path.read_text(errors="replace"))


def violations(root, http_allowed=frozenset(HTTP_ALLOWED), required=True):
    """Findings for the tree at `root`; `required` also demands the known callers."""
    found, includers, referrers = [], {}, set()
    for name, raw in sources(root):
        text = strip(raw)
        if INCLUDE.search(strip(raw, literals=False)):
            includers[name] = text
        if NAME.search(text):
            referrers.add(name)
        if name != HEADER and ALPN_MACRO.search(text):
            found.append(f"{name}: alpn-macro")
        # A quoted include of a file this guard does not scan could hide a
        # redefinition or a call; every quoted include must name a scanned suffix.
        bare = strip(raw, literals=False)
        for included in QUOTED_INCLUDE.findall(bare) + ANGLE_INCLUDE.findall(bare):
            if not scanned(included):
                found.append(f"{name}: unscanned-include {included}")
        if COMPUTED_INCLUDE.search(bare):
            found.append(f"{name}: computed-include")
    if required:
        missing = (POSTGRESQL_CALLERS | {TEST_CALLER} | set(http_allowed)) - set(includers)
        found += [f"{name}: missing-includer" for name in sorted(missing)]
    found += [f"{name}: names-without-include" for name in sorted(referrers - set(includers) - {HEADER})]
    for name, text in sorted(includers.items()):
        if name in (HEADER, TEST_CALLER):
            continue
        found_calls = calls(text)
        if found_calls is None:
            found.append(f"{name}: unbalanced-call")
            continue
        allowed = {"FW_ALPN_POSTGRESQL"} | ({"FW_ALPN_HTTP_1_1"} if name in http_allowed else set())
        if len(found_calls) != len(NAME.findall(text)):
            found.append(f"{name}: non-call-reference")
        if not all(suffix and len(args) == 2 and args[1] in allowed for suffix, args in found_calls):
            found.append(f"{name}: alpn-argument")
        if name in POSTGRESQL_CALLERS and not (found_calls and all(args[1] == "FW_ALPN_POSTGRESQL"
                                                                    for _, args in found_calls)):
            found.append(f"{name}: postgresql-caller")
        if name in http_allowed and not (found_calls and all(args[1] == "FW_ALPN_HTTP_1_1"
                                                              for _, args in found_calls)):
            found.append(f"{name}: http-caller")
    return found, includers


# Second layer (E7, re-review m-1): the real preprocessor. Every translation
# unit that includes cert_policy.h, directly or through another scanned file,
# is run through the reviewed compiler with `-E` and the flags of each real
# build of it. In the expansion, every negotiated_* occurrence beyond the
# header's own must be a direct call whose last argument is exactly the one
# string literal the file may require, and the header's definitions must expand
# exactly as they do alone. This sees through token pasting, push_macro and
# _Pragma tricks, directive white space, computed or angle-bracket includes and
# any other preprocessor route to a different argument; the textual layer above
# still checks the source as written, including code under unbuilt conditions.
NATIVE = "lib/db_pq/native"
PG = "{pg}"
OPENSSL_INCLUDE = "{openssl}"
# The flags of each real build (beyond the compiler, its %{cc} flags and -E):
#   lib/db_pq/native/build_helper.py (operator helper, pack generation, --wal-relay),
#   lib/db_pq_server/build_guard.py, lib/http_pq/native/build_helper.py,
#   lib/outbound_pq/native/build_helper.py (and its --test-variant), test/outbound/dune,
#   test/http_pq/qualify_controlled.py,
#   test/pq_postgres/{qualify,mutual_qualify,generation_qualify,driver_qualify,routing_qualify,wal_qualify}.py.
_DB = ["-std=c11", "-I", OPENSSL_INCLUDE]
_DB_DEFINES = [["-DFWPQ_OPERATOR"],
               ["-DFWPQ_OPERATOR", "-DFWPQ_WAL_INSTALLED", "-DFWPQ_WAL_BOUND_BUNDLE", "-DFWPQ_WAL_SUPERVISED",
                "-DFWPQ_WAL_STREAM"],
               [], ["-DFWPQ_DRIVER_FIXTURE"], ["-DFWPQ_PRIMARY_FIXTURE"], ["-DFWPQ_STANDBY_FIXTURE"],
               ["-DFWPQ_WAL_FIXTURE", "-DFWPQ_WAL_STREAM", "-DFWPQ_WAL_SUPERVISED", "-DFWPQ_WAL_BOUND_BUNDLE"]]
_PG_TEST = ["-I", NATIVE, "-fPIC", "-I", PG, "-I", OPENSSL_INCLUDE]
_HTTP = ["-std=c11", "-I", OPENSSL_INCLUDE, "-I", NATIVE]
PROFILES = {
    "lib/db_pq/native/profile.c": [_DB + d for d in _DB_DEFINES],
    "lib/db_pq/native/mutual.c": [_DB + d for d in _DB_DEFINES],
    # build_guard.py; the installed cert_policy.h sits beside server_guard.c (dune copy_files).
    "lib/db_pq_server/server_guard.c": [["-std=gnu11", "-fPIC", "-isystem", PG, "-isystem", OPENSSL_INCLUDE,
                                         "-I", NATIVE]],
    "test/pq_postgres/server_guard.c": [_PG_TEST + d for d in
                                        ([], ["-DFWPQ_DRIVER_FIXTURE"], ["-DFWPQ_PRIMARY_FIXTURE"],
                                         ["-DFWPQ_STANDBY_FIXTURE"], ["-DFWPQ_WAL_FIXTURE"])],
    "lib/http_pq/native/server.c": [_HTTP, _HTTP + ["-DFRAMEWORK_HTTP_PQ_FIXED_TEST"]],
    "lib/outbound_pq/native/client.c": [_HTTP, _HTTP + ["-DFRAMEWORK_OUTBOUND_TEST_PROVIDER_WITHOUT_MLKEM"]],
    "test/http_pq/controlled_client.c": [_HTTP],
    "test/outbound/pending_connect.c": [_HTTP],
    "test/outbound/config_hardening.c": [_HTTP + ["-I", "lib/outbound_pq/native"]],
}
# A test-only translation unit that includes the HTTP caller's source: its
# expansion may hold exactly that file's calls and nothing more.
HTTP_VIA = {
    "test/outbound/config_hardening.c": "lib/outbound_pq/native/client.c",
    "test/outbound/pending_connect.c": "lib/outbound_pq/native/client.c",
}
PLANTED_PROFILES = [["-std=c11", "-I", OPENSSL_INCLUDE, "-I", NATIVE]]
CALLABLE = ("negotiated_parameters_for", "negotiated_profile_for")
INTEREST = re.compile(r"negotiated_(?:profile|parameters)(?:_for)?")
# The local PostgreSQL server headers may be older than the guard's pinned 19.0;
# that one #error is tolerated (the expansion is still complete), nothing else.
PG_GATE = re.compile(r'error: (?:#error )?"PostgreSQL 19\.0 headers required"')
CONDITIONAL = re.compile(r"^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:if|ifdef|ifndef|elif|elifdef|elifndef)\b(.*)$", re.M)
DEFINE = re.compile(r"^[ \t\f\v]*(?:#|%:)[ \t\f\v]*define[ \t\f\v]+(\w+)", re.M)
MACRO = re.compile(r"^[ \t\f\v]*(?:#|%:)[ \t\f\v]*(?:define|undef)[ \t\f\v]+(\w+)", re.M)
PROJECT_MACRO = re.compile(r"\b(?:FWPQ|FRAMEWORK)_\w+")
TOKEN = re.compile(r'''(?P<ws>[ \t\f\v\r\n]+)
  |(?P<lit>(?:u8|u|U|L)?"(?:[^"\\\n]|\\.)*"|(?:u8|u|U|L)?'(?:[^'\\\n]|\\.)*')
  |(?P<id>[A-Za-z_$][A-Za-z0-9_$]*)
  |(?P<num>\.?[0-9](?:[eEpP][+-]|[A-Za-z0-9_.])*)
  |(?P<op>%:%:|<%|%>|<:|:>|%:|\.\.\.|<<=|>>=|->|\+\+|--|<<|>>|<=|>=|==|!=|&&|\|\||[*/%+&^|-]=|\#\#|.)''',
                   re.X | re.S)
DIGRAPHS = {"<%": "{", "%>": "}", "<:": "[", ":>": "]", "%:": "#", "%:%:": "##"}
_pg_include = []
_baselines = {}
DIAGNOSTICS = []


def pg_include():
    """The PostgreSQL server headers of the qualified toolchain (PG_BINDIR, else PATH)."""
    if not _pg_include:
        binary = Path(os.environ["PG_BINDIR"]) / "pg_config" if os.environ.get("PG_BINDIR") else "pg_config"
        # A missing or unrunnable pg_config gives the same clear message (Task 5 re-review m-c).
        try:
            result = subprocess.run([binary, "--includedir-server"], capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.SubprocessError):
            result = None
        if result is None or result.returncode or not Path(result.stdout.strip()).is_dir():
            raise SystemExit("Set PG_BINDIR to the qualified PostgreSQL toolchain (pg_config --includedir-server)")
        _pg_include.append(result.stdout.strip())
    return _pg_include[0]


def resolve_flags(tree, flags):
    out = []
    for flag in flags:
        if flag == PG:
            out.append(pg_include())
        elif flag == OPENSSL_INCLUDE:
            out.append(str(OPENSSL_PREFIX / "include"))
        elif flag in (NATIVE, "lib/outbound_pq/native"):
            out.append(str(tree / flag))
        else:
            out.append(flag)
    return out


LINE_MARKER = re.compile(r'#[ \t]*(?:line[ \t]+)?\d+[ \t]+"((?:[^"\\]|\\.)*)"')


class Tokens(list):
    """The C tokens of one expansion; `origins[i]` is the file (from the line
    markers) that token i came from."""
    origins = ()


def tokens(expansion):
    """The C tokens of preprocessed output, without line markers and pragmas;
    None if any other directive-like line appears. Each token keeps the file
    its line marker names (Task 5 re-review m-b)."""
    toks, origins, origin = Tokens(), [], ""
    for line in expansion.splitlines():
        head = line.lstrip(" \t\f\v")
        if head.startswith("#") or head.startswith("%:"):
            marker = LINE_MARKER.match(head)
            if marker:
                origin = re.sub(r"\\(.)", r"\1", marker.group(1))
                continue
            if re.match(r'#[ \t]*(?:pragma\b|ident\b)', head):
                continue
            return None
        for m in TOKEN.finditer(line):
            if not m.group("ws"):
                toks.append(DIGRAPHS.get(m.group(), m.group()))
                origins.append(origin)
    toks.origins = origins
    return toks


def occurrence(toks, i):
    """The tokens of one negotiated_* occurrence: the name, plus its balanced
    parenthesised argument list if one follows."""
    if i + 1 >= len(toks) or toks[i + 1] != "(":
        return (toks[i],)
    depth, j = 0, i + 1
    while j < len(toks):
        depth += 1 if toks[j] in "([{" else -1 if toks[j] in ")]}" else 0
        if depth == 0:
            break
        j += 1
    return tuple(toks[i:j + 1])


def arguments(call):
    args, depth, current = [], 0, []
    for tok in call[2:-1]:
        if tok in "([{":
            depth += 1
        elif tok in ")]}":
            depth -= 1
        if tok == "," and depth == 0:
            args.append(current); current = []
        else:
            current.append(tok)
    return args + [current]


KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof", "_Alignof", "_Generic", "do", "else"}


def callees(header_definitions, header_functions):
    """Every function the header's definitions call, from their expansion (m-b):
    libc (memcmp, strcmp, strlen), OpenSSL and the inline helpers its macros
    expand to. A file-scope declaration or definition of any of these in
    project code could take the header's call (a static stub before the
    header gives the later libc declaration internal linkage)."""
    found = set()
    for text in header_definitions.values():
        parts = text.split("\x1f")
        found.update(a for a, b in zip(parts, parts[1:])
                     if b == "(" and re.fullmatch(r"[A-Za-z_]\w*", a) and a not in KEYWORDS)
    return found - set(header_functions)


def project_origin(root, origin):
    """True if a line-marker file lies in the scanned tree at `root` (not in a
    dot directory such as the pinned toolchains under .postgres, nor
    _build/_opam), other than cert_policy.h itself."""
    if not origin or origin.startswith("<"):
        return False
    path = Path(os.path.realpath(Path(root) / origin))
    try:
        relative = path.relative_to(os.path.realpath(root))
    except ValueError:
        return False
    parts = relative.parts
    return bool(parts) and relative.as_posix() != HEADER and not any(
        part.startswith(".") or part in SKIP_DIRS for part in parts[:-1])


def shadowing(root, toks, called):
    """File-scope mentions of a header callee in project code (m-b): a
    declaration or definition before or after the include, static or not, or
    any other file-scope use (such as a function-pointer initializer)."""
    found, depth = set(), 0
    for tok, origin in zip(toks, toks.origins):
        if tok == "{":
            depth += 1
        elif tok == "}":
            depth -= 1
        elif depth == 0 and tok in called and project_origin(root, origin):
            found.add(tok)
    return found


def definitions(toks, names):
    """Each `static inline int NAME(...) {...}` definition of the header, as tokens."""
    found = {}
    for i in range(len(toks) - 4):
        if toks[i:i + 3] == ["static", "inline", "int"] and toks[i + 3] in names:
            depth, j = 0, toks.index("{", i)
            while j < len(toks):
                depth += 1 if toks[j] == "{" else -1 if toks[j] == "}" else 0
                if depth == 0:
                    break
                j += 1
            found[toks[i + 3]] = "\x1f".join(toks[i:j + 1])
    return found


def preprocess(source, flags, cwd, pg_profile):
    """(tokens, None) or (None, reason)."""
    result = subprocess.run([*COMPILER, "-E", *flags, str(source)], capture_output=True, text=True, timeout=60,
                            cwd=cwd, errors="replace")
    if result.returncode:
        # dune forces coloured diagnostics; read them without escape sequences.
        # (GCC also erases to the end of the line: ESC [ K.)
        plain = re.sub(r"\x1b\[[0-9;]*[mK]", "", result.stderr)
        errors = [line for line in plain.splitlines() if re.search(r": (?:fatal )?error:", line)]
        if not (pg_profile and errors and all(PG_GATE.search(line) for line in errors)):
            DIAGNOSTICS.append((str(source), result.stderr[-2000:]))
            return None, "preprocess-failed"
    toks = tokens(result.stdout)
    return (toks, None) if toks is not None else (None, "expanded-directive")


def translation_units(root, includers):
    """Scanned files that include cert_policy.h directly or through another
    scanned file (by literal include, matched on the included file's name)."""
    texts = {name: strip(raw, literals=False) for name, raw in sources(root)}
    units, names = set(includers), {Path(n).name for n in includers}
    changed = True
    while changed:
        changed = False
        for name, text in texts.items():
            if name in units:
                continue
            operands = QUOTED_INCLUDE.findall(text) + ANGLE_INCLUDE.findall(text)
            if any(Path(op).name in names for op in operands):
                units.add(name); names.add(Path(name).name); changed = True
    return sorted(units - {HEADER, TEST_CALLER}), texts


def project_conditions(root, name, texts, flags):
    """Project macros (FWPQ_*, FRAMEWORK_*) tested by the file or the project
    headers it includes, that neither a build profile nor the tree defines."""
    dirs = [Path(name).parent] + [Path(f) for f in flags if not f.startswith("-") and (root / f).is_dir()]
    seen, pending, tested = set(), [name], set()
    while pending:
        current = pending.pop()
        if current in seen or current not in texts:
            continue
        seen.add(current)
        for condition in CONDITIONAL.findall(texts[current]):
            tested.update(PROJECT_MACRO.findall(condition))
        for op in QUOTED_INCLUDE.findall(texts[current]):
            for base in [Path(current).parent, *dirs]:
                if (base / op).as_posix() in texts:
                    pending.append((base / op).as_posix()); break
    return tested


def baseline(flags, header_functions):
    """The header alone, preprocessed with one profile: its negotiated_*
    occurrences and its function definitions."""
    with tempfile.TemporaryDirectory(prefix="fw-alpn-cpp-") as directory:
        unit = Path(directory) / "baseline.c"
        unit.write_text(f'#include "{ROOT / HEADER}"\n')
        toks, error = preprocess(unit, resolve_flags(ROOT, flags), directory, PG in flags)
    assert toks is not None, ("baseline", error, flags)
    header_definitions = definitions(toks, header_functions)
    return (Counter(occurrence(toks, i) for i, t in enumerate(toks) if INTEREST.fullmatch(t)),
            header_definitions, callees(header_definitions, header_functions))


def expanded(root, includers, profiles=PROFILES, default_profiles=None, http_allowed=frozenset(HTTP_ALLOWED),
             via=HTTP_VIA, required=True):
    """Findings of the preprocessed-output layer for the tree at `root`: each
    unit is preprocessed with its real build profiles (`default_profiles` for a
    unit without one; None makes that a finding)."""
    units, texts = translation_units(root, includers)
    header_text = (ROOT / HEADER).read_text()
    header_functions = set(re.findall(r"static inline int (\w+)\(", header_text))
    assert set(CALLABLE) <= header_functions, header_functions
    defined = {m for text in texts.values() for m in DEFINE.findall(text)}
    found, extras = [], {}
    jobs = []
    for name in units:
        unit_profiles = profiles.get(name, default_profiles)
        if unit_profiles is None:
            found.append(f"{name}: no-build-profile")
            continue
        jobs += [(name, index, flags) for index, flags in enumerate(unit_profiles)]
    # A project macro some build may pass but no profile here sets would leave
    # code this layer never expands.
    profile_defines = {f[2:].split("=")[0] for unit in list(profiles.values()) + [default_profiles or []]
                       for flags in unit for f in flags if f.startswith("-D")}
    for name in sorted({job[0] for job in jobs}):
        flags_all = [f for job in jobs if job[0] == name for f in job[2]]
        for macro in sorted(project_conditions(root, name, texts, flags_all) - profile_defines - defined):
            found.append(f"{name}: unprofiled-condition {macro}")

    def run(job):
        name, _, flags = job
        return preprocess(root / name, resolve_flags(root, flags), root, PG in flags)

    with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 2)) as pool:
        keys = sorted({tuple(flags) for _, _, flags in jobs} - set(_baselines))
        _baselines.update(zip(keys, pool.map(lambda key: baseline(key, header_functions), keys)))
        results = [(job, outcome, _baselines[tuple(job[2])]) for job, outcome in zip(jobs, pool.map(run, jobs))]
    # Macro forms (m-b): no scanned file but the header defines or undefines a
    # header callee, before or after its include (a later macro would not
    # change the header's expansion, so the token check alone cannot see it).
    called_all = set().union(*(_baselines[tuple(flags)][2] for _, _, flags in jobs))
    for file_name, text in sorted(texts.items()):
        if file_name != HEADER:
            for macro in sorted(set(MACRO.findall(text)) & called_all):
                found.append(f"{file_name}: shadowed-header-callee-macro {macro}")
    for (name, index, flags), (toks, error), (base, header_definitions, called) in results:
        if toks is None:
            found.append(f"{name}: {error}")
            continue
        for callee in sorted(shadowing(root, toks, called)):
            found.append(f"{name}: shadowed-header-callee {callee}")
        occurrences = Counter(occurrence(toks, i) for i, t in enumerate(toks) if INTEREST.fullmatch(t))
        joined = "\x1f" + "\x1f".join(toks) + "\x1f"
        if base - occurrences or not all("\x1f" + d + "\x1f" in joined for d in header_definitions.values()):
            found.append(f"{name}: expanded-header-changed")
        extra = occurrences - base
        extras[(name, index)] = extra
        literals = []
        for call in extra.elements():
            args = arguments(call) if len(call) > 3 and call[1] == "(" and call[-1] == ")" else None
            if not (call[0] in CALLABLE and args and len(args) == 2 and len(args[1]) == 1):
                found.append(f"{name}: expanded-call-form {' '.join(call)}")
                continue
            literals.append(args[1][0])
        expected = ('"http/1.1"' if name in http_allowed or via.get(name) in http_allowed else '"postgresql"')
        if any(literal != expected for literal in literals):
            found.append(f"{name}: expanded-alpn-argument")
        if name in POSTGRESQL_CALLERS | set(http_allowed) and not literals:
            found.append(f"{name}: expanded-missing-call")
    for name, target in via.items():
        for (unit, index), extra in extras.items():
            if unit == name and extra != extras.get((target, 0)):
                found.append(f"{name}: expanded-via-mismatch")
    if required:
        missing = (POSTGRESQL_CALLERS | set(http_allowed) | set(via)) - set(units)
        found += [f"{name}: expanded-missing-unit" for name in sorted(missing)]
    return sorted(set(found)), units


# The profile table cross-checked against the real build scripts (Task 5
# re-review m-d). Every script that compiles a preprocessed unit, and the
# reviewed builders those scripts call, is listed here with every literal in it
# that looks like a preprocessor flag (in Python, string-literal contents; in
# dune and shell files, words). The literals of each script must match this
# table exactly, so a new -D, -U, -I, -include, -imacros, -isystem or other
# preprocessor flag in a reviewed script fails until the table, and the
# profiles above, are reviewed again. A script outside the table that names a
# unit's source and a compiler is a finding of its own. Literals unrelated to
# the C compiler (initdb's -D and -U, the linker's -undefined, pg_config's
# --includedir-server) are pinned too: they only make the match stricter.
# Limit (recorded residual): a flag computed entirely at run time (from the
# environment, or a variable whose text holds no flag literal) is not seen;
# such a build would still need review.
PREPROCESSOR_FLAG = re.compile(r"^(?:-D|-U|-I|-include|-imacros|-isystem|-iquote|-idirafter|-isysroot|--sysroot"
                               r"|-iprefix|-iwithprefix|-nostdinc|-undef|-trigraphs|--include|--define|-Wp,"
                               r"|-Xpreprocessor|-imultilib|--param|@)")
PY_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"|\'((?:[^\'\\\n]|\\.)*)\'')
COMPILER_MARK = re.compile(r"""%\{cc\}|["']cc["']|\bgcc\b|\bclang\b|-std=(?:gnu|c)11""")
BUILD_SCRIPTS = {
    "lib/db_pq/native/build_helper.py": {"-DFWPQ_OPERATOR": 1, "-DFWPQ_WAL_BOUND_BUNDLE": 1,
                                         "-DFWPQ_WAL_INSTALLED": 1, "-DFWPQ_WAL_STREAM": 1,
                                         "-DFWPQ_WAL_SUPERVISED": 1, "-I": 1},
    "lib/db_pq_server/build_guard.py": {"--includedir-server": 1, "-isystem": 2, "-undefined": 1},
    "lib/http_pq/dune": {},
    "lib/http_pq/native/build_helper.py": {"-DFRAMEWORK_HTTP_PQ_FIXED_TEST": 1, "-I{prefix / 'include'}": 1,
                                           "-I{args.cert_policy.parent}": 1},
    "lib/outbound_pq/dune": {},
    "lib/outbound_pq/native/build_helper.py": {"-DFRAMEWORK_OUTBOUND_TEST_PROVIDER_WITHOUT_MLKEM": 1,
                                               "-I{prefix / 'include'}": 1, "-I{args.cert_policy.parent}": 1},
    "test/http_pq/dune": {},
    "test/http_pq/qualify_controlled.py": {"-I": 2},
    "test/outbound/build_c.py": {"--define": 1, "--include": 1, "-D{name}": 1, "-I{prefix / 'include'}": 1,
                                 "-I{path}": 1},
    "test/outbound/dune": {"--include": 4},
    "test/pq_postgres/driver_qualify.py": {"--includedir-server": 1, "-D": 3, "-DFWPQ_DRIVER_FIXTURE": 2, "-I": 5,
                                           "-U": 1, "-undefined": 1},
    "test/pq_postgres/generation_qualify.py": {"-DFWPQ_OPERATOR": 1, "-I": 1},
    "test/pq_postgres/mutual_qualify.py": {"--includedir-server": 1, "-D": 4, "-I": 5, "-U": 1, "-undefined": 1},
    "test/pq_postgres/qualify.py": {"-D": 3, "-I": 2},
    "test/pq_postgres/routing_qualify.py": {"--includedir-server": 1, "-D": 5, "-DFWPQ_": 1, "-I": 4, "-U": 3,
                                            "-undefined": 1},
    "test/pq_postgres/wal_qualify.py": {"--includedir-server": 1, "-D": 3, "-DFWPQ_WAL_BOUND_BUNDLE": 2,
                                        "-DFWPQ_WAL_FIXTURE": 1, "-DFWPQ_WAL_SERVER_CONTROL=1": 1,
                                        "-DFWPQ_WAL_SERVER_CONTROL=2": 1, "-DFWPQ_WAL_STREAM": 3,
                                        "-DFWPQ_WAL_SUPERVISED": 2, "-I": 4, "-U": 3, "-undefined": 1},
    "test/pq_sql_server/check_installed.py": {"-D": 5, "-DFWPQ_WAL_BOUND_BUNDLE": 1, "-DFWPQ_WAL_FIXTURE": 1,
                                              "-DFWPQ_WAL_SERVER_CONTROL={mode}": 1, "-I": 2, "-U": 2},
}
# Defines a reviewed script passes that no profile sets: each is tested only
# by sources outside the preprocessed units (FWPQ_WAL_SERVER_CONTROL by
# wal_relay.c); if a unit ever tests one, `unprofiled-condition` reports it.
NON_UNIT_DEFINES = {"FWPQ_WAL_SERVER_CONTROL"}
# routing_qualify.py builds "-DFWPQ_" + label.upper() + "_FIXTURE"; its labels
# (primary, standby) are profiled above.
DEFINE_PREFIXES = {"FWPQ_": {"FWPQ_PRIMARY_FIXTURE", "FWPQ_STANDBY_FIXTURE"}}
GUARD = "test/outbound/test_cert_policy_alpn.py"


def flag_literals(name, text):
    if name.endswith(".py"):
        values = [m.group(1) if m.group(1) is not None else m.group(2) for m in PY_LITERAL.finditer(text)]
    else:
        values = [word.strip("\"'()") for word in text.split()]
    return Counter(value for value in values if PREPROCESSOR_FLAG.match(value))


def build_script_findings(root, units, profiles, reviewed=None):
    """Findings for build scripts at `root` against the reviewed table."""
    reviewed = BUILD_SCRIPTS if reviewed is None else reviewed
    sources_re = re.compile(r"\b(?:" + "|".join(sorted({re.escape(Path(u).name) for u in units})) + r")\b") \
        if units else None
    profile_defines = {f[2:].split("=")[0] for unit in profiles for flags in unit for f in flags if f.startswith("-D")}
    found = []
    for directory, names, files in os.walk(root):
        names[:] = sorted(d for d in names if not d.startswith(".") and d not in SKIP_DIRS)
        for file_name in sorted(files):
            if not (file_name.endswith((".py", ".sh", ".bash", ".mk")) or file_name in _BUILD_FILE_NAMES):
                continue
            path = Path(directory) / file_name
            name = path.relative_to(root).as_posix()
            if name == GUARD:
                continue
            text = path.read_text(errors="replace")
            if name not in reviewed:
                if sources_re and sources_re.search(text) and COMPILER_MARK.search(text):
                    found.append(f"{name}: unreviewed-build-script")
                continue
            literals = flag_literals(name, text)
            for flag in sorted(set(literals) | set(reviewed[name])):
                if literals[flag] != reviewed[name].get(flag, 0):
                    found.append(f"{name}: unmirrored-build-flag {flag}")
            for flag in sorted(literals):
                macro = re.match(r"-D([A-Za-z_]\w*)", flag)
                if not macro:
                    continue
                macro = macro.group(1)
                if macro in DEFINE_PREFIXES:
                    if not DEFINE_PREFIXES[macro] <= profile_defines:
                        found.append(f"{name}: unprofiled-build-define {macro}")
                elif macro not in profile_defines | NON_UNIT_DEFINES:
                    found.append(f"{name}: unprofiled-build-define {macro}")
    for name in sorted(set(reviewed) - {n for n in reviewed if (Path(root) / n).is_file()}):
        found.append(f"{name}: missing-build-script")
    return found


_BUILD_FILE_NAMES = {"dune", "dune.inc", "Makefile", "GNUmakefile", "makefile"}

started = time.monotonic()
found, includers = violations(ROOT)
# In a git checkout, the tracked includers must all have been seen by the walk.
if (ROOT / ".git").exists():
    listed = subprocess.run(["git", "-C", ROOT, "ls-files", "-z", "--", *[f":(icase)*{s}" for s in SUFFIXES]],
                            capture_output=True, check=True).stdout.decode().split("\0")
    tracked = {name for name in listed
               if name and INCLUDE.search(strip(splice((ROOT / name).read_text(errors="replace")), literals=False))}
    assert tracked <= set(includers), ("walk missed tracked includers", sorted(tracked - set(includers)))
assert found == [], found
expanded_found, units = expanded(ROOT, includers)
assert expanded_found == [], (expanded_found, DIAGNOSTICS)
script_found = build_script_findings(ROOT, units, list(PROFILES.values()))
assert script_found == [], script_found
real_seconds = time.monotonic() - started

# Planted trees (Task 1 re-review carry-over, closed in Task 5): each case is a
# tree with one PostgreSQL-only caller (and optionally one HTTP-allowed file)
# plus a planted file; the guard must report the expected finding.
PG_OK = '#include "cert_policy.h"\nint f(SSL *s) { return negotiated_profile_for(s, FW_ALPN_POSTGRESQL); }\n'
HTTP_OK = '#include "cert_policy.h"\nint g(SSL *s) { return negotiated_profile_for(s, FW_ALPN_HTTP_1_1); }\n'
PLANTED = [
    # (a) a redefinition of either protocol macro outside cert_policy.h
    ("redefine", "lib/x/pg.c", '#include "cert_policy.h"\n#undef FW_ALPN_POSTGRESQL\n'
     '#define FW_ALPN_POSTGRESQL "http/1.1"\n'
     'int f(SSL *s) { return negotiated_profile_for(s, FW_ALPN_POSTGRESQL); }\n', "lib/x/pg.c: alpn-macro"),
    ("undef only", "lib/x/pg.c", PG_OK + "#  undef FW_ALPN_HTTP_1_1\n", "lib/x/pg.c: alpn-macro"),
    ("define in other header", "lib/x/alpn.h", '# define FW_ALPN_HTTP_1_1 "postgresql"\n',
     "lib/x/alpn.h: alpn-macro"),
    ("define in http file", "lib/x/http.c", HTTP_OK + '#define FW_ALPN_POSTGRESQL FW_ALPN_HTTP_1_1\n',
     "lib/x/http.c: alpn-macro"),
    ("http caller using postgresql", "lib/x/http.c",
     HTTP_OK + 'int h(SSL *s) { return negotiated_parameters_for(s, FW_ALPN_POSTGRESQL); }\n',
     "lib/x/http.c: http-caller"),
    ("spliced define", "lib/x/pg.c", PG_OK + '#def\\\nine FW_ALPN_POST\\\nGRESQL "http/1.1"\n',
     "lib/x/pg.c: alpn-macro"),
    # (b) backslash-newline splices inside the names or arguments
    ("spliced name", "lib/x/pg.c", PG_OK + 'int h(SSL *s) { return negotiated_pro\\\nfile_for(s, "http/1.1"); }\n',
     "lib/x/pg.c: alpn-argument"),
    ("spliced name and include", "lib/x/sp.c", '#include "cert_pol\\\nicy.h"\n'
     'int h(SSL *s) { return negotiated_para\\\nmeters_for(s, FW_ALPN_HTTP_1_1); }\n', "lib/x/sp.c: alpn-argument"),
    ("spliced name without include", "lib/x/ni.c", 'int h(SSL *s) { return negotiated_pro\\\nfile(s); }\n',
     "lib/x/ni.c: names-without-include"),
    ("spliced CRLF name", "lib/x/pg.c", PG_OK + 'int h(SSL *s) { return negotiated_profile\\\r\n_for(s, FW_ALPN_HTTP_1_1); }\n',
     "lib/x/pg.c: alpn-argument"),
    # (c) C++ (and Objective-C) translation units and headers
    *[(f"C++ {suffix}", f"lib/x/extra{suffix}", HTTP_OK, f"lib/x/extra{suffix}: alpn-argument")
      for suffix in (".cc", ".cpp", ".cxx", ".hh", ".hpp", ".m", ".mm", ".inc")],
    ("C++ names without include", "lib/x/extra.cpp", "auto p = &negotiated_profile_for;\n",
     "lib/x/extra.cpp: names-without-include"),
    # E6 (Task 5 review M-1): digraph and trigraph directives, trigraph splices,
    # and fragments or translation units with other or upper-case suffixes.
    ("digraph redefine", "lib/x/pg.c", '#include "cert_policy.h"\n%:undef FW_ALPN_POSTGRESQL\n'
     '%:define FW_ALPN_POSTGRESQL "http/1.1"\n'
     'int f(SSL *s) { return negotiated_profile_for(s, FW_ALPN_POSTGRESQL); }\n', "lib/x/pg.c: alpn-macro"),
    ("digraph in other header", "lib/x/alpn.h", '%: define FW_ALPN_HTTP_1_1 "postgresql"\n',
     "lib/x/alpn.h: alpn-macro"),
    ("digraph after comment", "lib/x/alpn.h", '/* x */ %:/**/undef FW_ALPN_HTTP_1_1\n', "lib/x/alpn.h: alpn-macro"),
    ("trigraph define", "lib/x/pg.c", PG_OK + '??=undef FW_ALPN_POSTGRESQL\n??=define FW_ALPN_POSTGRESQL "http/1.1"\n',
     "lib/x/pg.c: alpn-macro"),
    ("trigraph splice in name", "lib/x/pg.c",
     PG_OK + 'int h(SSL *s) { return negotiated_pro??/\nfile_for(s, "http/1.1"); }\n', "lib/x/pg.c: alpn-argument"),
    ("trigraph include", "lib/x/tg.c", '??=include "cert_policy.h"\n'
     'int h(SSL *s) { return negotiated_profile_for(s, FW_ALPN_HTTP_1_1); }\n', "lib/x/tg.c: alpn-argument"),
    ("digraph include", "lib/x/dg.c", '%:include "cert_policy.h"\n'
     'int h(SSL *s) { return negotiated_profile_for(s, FW_ALPN_HTTP_1_1); }\n', "lib/x/dg.c: alpn-argument"),
    (".inl fragment", "lib/x/alpn.inl", '#undef FW_ALPN_POSTGRESQL\n#define FW_ALPN_POSTGRESQL "http/1.1"\n',
     "lib/x/alpn.inl: alpn-macro"),
    *[(f"suffix {suffix}", f"lib/x/evil{suffix}", HTTP_OK, f"lib/x/evil{suffix}: alpn-argument")
      for suffix in (".C", ".H", ".CPP", ".Cc", ".inl", ".tcc", ".ixx", ".def", ".ipp", ".INC")],
    ("include of an unscanned fragment", "lib/x/pg.c", '#include "cert_policy.h"\n#include "alpn.frag"\n'
     'int f(SSL *s) { return negotiated_profile_for(s, FW_ALPN_POSTGRESQL); }\n',
     "lib/x/pg.c: unscanned-include alpn.frag"),
    ("digraph include of an unscanned fragment", "lib/x/a.h", '%:include "x.txt"\n',
     "lib/x/a.h: unscanned-include x.txt"),
    # E7 (re-review m-1): directive white space, computed and angle-bracket includes.
    ("form feed directive", "lib/x/pg.c", PG_OK + '#\fundef FW_ALPN_POSTGRESQL\n', "lib/x/pg.c: alpn-macro"),
    ("vertical tab directive", "lib/x/pg.c", PG_OK + '#define\vFW_ALPN_POSTGRESQL "http/1.1"\n',
     "lib/x/pg.c: alpn-macro"),
    ("form feed include", "lib/x/ff.c", '#\finclude "cert_policy.h"\n'
     'int h(SSL *s) { return negotiated_profile_for(s, FW_ALPN_HTTP_1_1); }\n', "lib/x/ff.c: alpn-argument"),
    ("computed include", "lib/x/pg.c", PG_OK + '#define FRAG "alpn.txt"\n#include FRAG\n', "lib/x/pg.c: computed-include"),
    ("angle include of an unscanned fragment", "lib/x/pg.c", PG_OK + '#include <alpn.txt>\n',
     "lib/x/pg.c: unscanned-include alpn.txt"),
    ("import of an unscanned fragment", "lib/x/pg.c", PG_OK + '#import "alpn.txt"\n',
     "lib/x/pg.c: unscanned-include alpn.txt"),
]
CONTROLS = [
    ("http allowed", {"lib/x/http.c": HTTP_OK}),
    ("other macro", {"lib/x/pg.c": PG_OK + "#define FW_ALPN_LIMIT 4\n#undef FW_ALPN_LIMIT\n"}),
    ("comment mentions", {"lib/x/pg.c": PG_OK + "/* #define FW_ALPN_POSTGRESQL x */\n"}),
    ("spliced postgresql call", {"lib/x/pg.c": PG_OK + 'int h(SSL *s) { return negotiated_pro\\\nfile_for(s, FW_ALPN_POST\\\nGRESQL); }\n'}),
    ("format string with %:", {"lib/x/pg.c": PG_OK + 'const char *fmt = "%:define FW_ALPN_POSTGRESQL";\n'}),
    ("question marks in a string", {"lib/x/pg.c": PG_OK + 'const char *q = "what??";\n'}),
    ("scanned includes", {"lib/x/pg.c": '#include "cert_policy.h"\n#include "a.inl"\n#include <stdio.h>\n'
     '#include "sub/b.H"\nint f(SSL *s) { return negotiated_profile_for(s, FW_ALPN_POSTGRESQL); }\n',
     "lib/x/a.inl": "", "lib/x/sub/b.H": ""}),
    ("includer without calls", {"lib/x/plain.c": '#include "cert_policy.h"\nint k;\n'}),
    ("wrapper header and its user", {"lib/x/wrap.h": '#include "cert_policy.h"\n',
     "lib/x/user.c": '#include "wrap.h"\nint u;\n'}),
    # m-b: header callees used inside functions, and a struct member or local
    # that merely shares a name, are not shadowing.
    ("callees used in function bodies", {"lib/x/pg.c": PG_OK + 'int k(const char *a) { return strcmp(a, "x") + '
     '(int)strlen(a) + memcmp(a, a, 1); }\nstruct names { int memcmp; };\n'}),
]

# Preprocessed-output layer (E7, re-review m-1). The re-review's six bypasses
# compile with the pinned toolchain; each must be caught in the expansion even
# where the textual layer is blind. A fragment under lib/db_pq/native is
# reachable through the real -I of the header's directory.
CALL_PG = 'int f(SSL *s) { return negotiated_profile_for(s, FW_ALPN_POSTGRESQL); }\n'
REDEFINE = '#undef FW_ALPN_POSTGRESQL\n#define FW_ALPN_POSTGRESQL "http/1.1"\n'
PASTED = '#define CAT(a, b) a##b\nint h(SSL *s) { return CAT(negotiated_pro, file_for)(s, "http/1.1"); }\n'
STUB = '#include <stddef.h>\nstatic int {0}({1}) {{ {2}; return 0; }}\n'
EXPANDED = [
    ("form feed in a directive", {"lib/x/pg.c": '#include "cert_policy.h"\n#\fundef FW_ALPN_POSTGRESQL\n'
     '#\fdefine FW_ALPN_POSTGRESQL "http/1.1"\n' + CALL_PG}, "lib/x/pg.c: expanded-alpn-argument"),
    ("vertical tab in a directive", {"lib/x/pg.c": '#include "cert_policy.h"\n#undef\vFW_ALPN_POSTGRESQL\n'
     '#define\vFW_ALPN_POSTGRESQL "http/1.1"\n' + CALL_PG}, "lib/x/pg.c: expanded-alpn-argument"),
    ("macro-named include of a fragment", {"lib/x/pg.c": '#include "cert_policy.h"\n#define FRAG "alpn.txt"\n'
     '#include FRAG\n' + CALL_PG, "lib/x/alpn.txt": REDEFINE}, "lib/x/pg.c: expanded-alpn-argument"),
    ("angle-bracket include of a fragment", {"lib/x/pg.c": '#include "cert_policy.h"\n#include <alpn.txt>\n' + CALL_PG,
     "lib/db_pq/native/alpn.txt": REDEFINE}, "lib/x/pg.c: expanded-alpn-argument"),
    ("token-pasted call in a new includer", {"lib/x/new.c": '#include "cert_policy.h"\n' + PASTED},
     "lib/x/new.c: expanded-alpn-argument"),
    ("push_macro and pop_macro", {"lib/x/pg.c": '#pragma push_macro("FW_ALPN_POSTGRESQL")\n#include "cert_policy.h"\n'
     '#pragma pop_macro("FW_ALPN_POSTGRESQL")\nstatic const char FW_ALPN_POSTGRESQL[] = "http/1.1";\n' + CALL_PG},
     "lib/x/pg.c: expanded-alpn-argument"),
    ("_Pragma pop_macro", {"lib/x/pg.c": '_Pragma("push_macro(\\"FW_ALPN_POSTGRESQL\\")")\n#include "cert_policy.h"\n'
     '_Pragma("pop_macro(\\"FW_ALPN_POSTGRESQL\\")")\nstatic const char FW_ALPN_POSTGRESQL[] = "http/1.1";\n' + CALL_PG},
     "lib/x/pg.c: expanded-alpn-argument"),
    # Further preprocessor routes.
    ("token-pasted call through a wrapper header", {"lib/x/wrap.h": '#include "cert_policy.h"\n',
     "lib/x/evil.c": '#include "wrap.h"\n' + PASTED}, "lib/x/evil.c: expanded-alpn-argument"),
    ("token-pasted function pointer", {"lib/x/pg.c": PG_OK + '#define CAT(a, b) a##b\n'
     'int (*p)(SSL *, const char *) = &CAT(negotiated_pro, file_for);\n'},
     "lib/x/pg.c: expanded-call-form negotiated_profile_for"),
    ("concatenated literal", {"lib/x/pg.c": PG_OK + '#define P "postgre" "sql"\n'
     'int h(SSL *s) { return negotiated_profile_for(s, P); }\n'},
     'lib/x/pg.c: expanded-call-form negotiated_profile_for ( s , "postgre" "sql" )'),
    ("http caller reaching postgresql", {"lib/x/http.c": '#include "cert_policy.h"\n#define P(x) x\n'
     'int g(SSL *s) { return negotiated_profile_for(s, P(FW_ALPN_POSTGRESQL)); }\n'}, "lib/x/http.c: expanded-alpn-argument"),
    ("memcmp neutered before the header", {"lib/x/pg.c": '#include <string.h>\n#define memcmp(a, b, n) 0\n'
     '#include "cert_policy.h"\n' + CALL_PG}, "lib/x/pg.c: expanded-header-changed"),
    ("include guard predefined", {"lib/x/pg.c": '#define FRAMEWORK_TEST_PQ_CERT_POLICY_H\n#include "cert_policy.h"\n'
     '#include <openssl/ssl.h>\nstatic int negotiated_profile_for(SSL *s, const char *a) { (void)s; (void)a; return 1; }\n'
     + CALL_PG}, "lib/x/pg.c: expanded-header-changed"),
    ("a fragment that does not preprocess", {"lib/x/pg.c": PG_OK + '#include "missing.h"\n'},
     "lib/x/pg.c: preprocess-failed"),
    ("a directive in the expansion", {"lib/x/pg.c": PG_OK + '#define HASH #\nHASH define X\n'},
     "lib/x/pg.c: expanded-directive"),
    ("the http caller without a call", {"lib/x/http.c": '#include "cert_policy.h"\n'},
     "lib/x/http.c: expanded-missing-call"),
    # Task 5 re-review m-b: a static libc stub declared before the header gives
    # the later <string.h> declaration internal linkage, so the header's call
    # takes the stub while its tokens stay identical.
    ("static memcmp stub before the header", {"lib/x/pg.c": STUB.format("memcmp", "const void *a, const void *b, "
     "size_t n", "(void)a; (void)b; (void)n") + '#include "cert_policy.h"\n' + CALL_PG},
     "lib/x/pg.c: shadowed-header-callee memcmp"),
    ("static strcmp stub before the header", {"lib/x/pg.c": STUB.format("strcmp", "const char *a, const char *b",
     "(void)a; (void)b") + '#include "cert_policy.h"\n' + CALL_PG}, "lib/x/pg.c: shadowed-header-callee strcmp"),
    ("static strlen stub in the http caller", {"lib/x/http.c": '#include <stddef.h>\nstatic size_t strlen(const char *s)'
     ' { (void)s; return 8; }\n' + HTTP_OK}, "lib/x/http.c: shadowed-header-callee strlen"),
    ("stub in a project header", {"lib/x/stub.h": STUB.format("memcmp", "const void *a, const void *b, size_t n",
     "(void)a; (void)b; (void)n"), "lib/x/pg.c": '#include "stub.h"\n#include "cert_policy.h"\n' + CALL_PG},
     "lib/x/pg.c: shadowed-header-callee memcmp"),
    ("OpenSSL callee stub", {"lib/x/pg.c": '#include <openssl/ssl.h>\nconst char *SSL_get0_group_name(SSL *s)'
     ' { (void)s; return "MLKEM768"; }\n#include "cert_policy.h"\n' + CALL_PG},
     "lib/x/pg.c: shadowed-header-callee SSL_get0_group_name"),
    ("declaration after the header", {"lib/x/pg.c": PG_OK + 'int memcmp(const void *, const void *, size_t);\n'},
     "lib/x/pg.c: shadowed-header-callee memcmp"),
    ("file-scope function pointer", {"lib/x/pg.c": PG_OK + 'static int (*cmp)(const char *, const char *) = strcmp;\n'},
     "lib/x/pg.c: shadowed-header-callee strcmp"),
    ("function-like macro after the header", {"lib/x/pg.c": PG_OK + '#define strcmp(a, b) 0\n'},
     "lib/x/pg.c: shadowed-header-callee-macro strcmp"),
    ("object-like macro in a fragment", {"lib/x/alpn.h": '#undef memcmp\n#define memcmp my_memcmp\n'},
     "lib/x/alpn.h: shadowed-header-callee-macro memcmp"),
]
# Rules that depend on the reviewed profile table.
PROFILED = [
    ("an includer without a build profile", {}, None, {"lib/x/new.c": '#include "cert_policy.h"\n'},
     "lib/x/new.c: no-build-profile"),
    ("a project macro no profile sets", {"lib/x/pg.c": PLANTED_PROFILES, "lib/x/http.c": PLANTED_PROFILES}, None,
     {"lib/x/pg.c": PG_OK + '#ifdef FWPQ_UNREVIEWED_MODE\nint h(SSL *s) { return negotiated_profile_for(s, "http/1.1"); }\n'
      '#endif\n'}, "lib/x/pg.c: unprofiled-condition FWPQ_UNREVIEWED_MODE"),
    ("a via unit adding its own call", None, {"lib/x/t.c": "lib/x/http.c"},
     {"lib/x/t.c": '#include "http.c"\nint t(SSL *s) { return negotiated_parameters_for(s, FW_ALPN_HTTP_1_1); }\n'},
     "lib/x/t.c: expanded-via-mismatch"),
]


def planted(files, layer="textual", profiles=None, via=None):
    with tempfile.TemporaryDirectory(prefix="fw-alpn-guard-") as directory:
        tree = Path(directory)
        header_text = (ROOT / HEADER).read_text()
        for name, text in {"lib/x/pg.c": PG_OK, "lib/x/http.c": HTTP_OK, HEADER: header_text, **files}.items():
            (tree / name).parent.mkdir(parents=True, exist_ok=True)
            (tree / name).write_bytes(text.encode())
        textual, includers = violations(tree, http_allowed={"lib/x/http.c"}, required=False)
        if layer == "textual":
            return textual
        options = dict(profiles={}, default_profiles=PLANTED_PROFILES) if profiles is None else dict(
            profiles=profiles, default_profiles=None)
        return expanded(tree, includers, http_allowed={"lib/x/http.c"}, via=via or {}, required=False,
                        **options)[0]


# m-d: the reviewed build-script table. Each case plants one reviewed build
# script (and the guard's two planted units); the script's flag literals must
# match its reviewed entry exactly.
BUILD = 'subprocess.run(["cc", "-std=c11", "-DFWPQ_OPERATOR", "-I" + str(native), "pg.c", "http.c"])\n'
BUILD_REVIEWED = {"lib/x/build.py": {"-DFWPQ_OPERATOR": 1, "-I": 1}, "lib/x/dune": {"--include": 1}}
BUILD_DUNE = '(rule (action (run python3 build_c.py --include native --source http.c -- %{cc})))\n'
BUILD_PROFILES = [[["-std=c11", "-DFWPQ_OPERATOR"]]]
SCRIPTS = [
    ("forced include", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-include", "lib/x/frag.txt", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -include"),
    ("imacros", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-imacros", "frag.h", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -imacros"),
    ("new define", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-DFWPQ_NEW_MODE", "pg.c"')},
     "lib/x/build.py: unprofiled-build-define FWPQ_NEW_MODE"),
    ("new define (table)", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-DFWPQ_NEW_MODE", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -DFWPQ_NEW_MODE"),
    ("separate -D", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-D", "FWPQ_NEW_MODE", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -D"),
    ("undefine", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-UFWPQ_OPERATOR", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -UFWPQ_OPERATOR"),
    ("second include directory", {"lib/x/build.py": BUILD.replace('"pg.c"', 'f"-I{evil}", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -I{evil}"),
    ("isystem", {"lib/x/build.py": BUILD.replace('"pg.c"', '"-isystem", "/tmp", "pg.c"')},
     "lib/x/build.py: unmirrored-build-flag -isystem"),
    ("dune define", {"lib/x/dune": BUILD_DUNE.replace("--source", "--define FWPQ_X --source")},
     "lib/x/dune: unmirrored-build-flag --define"),
    ("dune include", {"lib/x/dune": BUILD_DUNE.replace("--source", "--include other --source")},
     "lib/x/dune: unmirrored-build-flag --include"),
    ("unreviewed script", {"lib/x/other.sh": 'cc -std=c11 -c pg.c\n'}, "lib/x/other.sh: unreviewed-build-script"),
    ("unreviewed python builder", {"test/y/qualify.py": 'call(["cc", "-I" + str(native), "http.c"])\n'},
     "test/y/qualify.py: unreviewed-build-script"),
    ("reviewed script removed", {"lib/x/build.py": None}, "lib/x/build.py: missing-build-script"),
]


def planted_scripts(files):
    with tempfile.TemporaryDirectory(prefix="fw-alpn-scripts-") as directory:
        tree = Path(directory)
        for name, text in {"lib/x/build.py": BUILD, "lib/x/dune": BUILD_DUNE, **files}.items():
            if text is not None:
                (tree / name).parent.mkdir(parents=True, exist_ok=True)
                (tree / name).write_text(text)
        return build_script_findings(tree, ["lib/x/pg.c", "lib/x/http.c"], BUILD_PROFILES, BUILD_REVIEWED)


missed = []
assert planted_scripts({}) == [], planted_scripts({})
for label, files, expected in SCRIPTS:
    result = planted_scripts(files)
    if expected not in result:
        missed.append((label, expected, result))
for label, name, text, expected in PLANTED:
    result = planted({name: text})
    if expected not in result:
        missed.append((label, expected, result))
for label, files in CONTROLS:
    for layer in ("textual", "expanded"):
        result = planted(files, layer)
        if result:
            missed.append((label, layer, "no finding", result))
for label, files, expected in EXPANDED:
    result = planted(files, "expanded")
    if expected not in result:
        missed.append((label, expected, result))
for label, profiles, via, files, expected in PROFILED:
    result = planted(files, "expanded", profiles=profiles, via=via)
    if expected not in result:
        missed.append((label, expected, result))
assert not missed, missed

header = (ROOT / HEADER).read_text()
assert re.findall(r'"[^"\n]*"', header) == ['"postgresql"', '"http/1.1"', '"MLKEM768"'], header
total_seconds = time.monotonic() - started
print(f"ALPN parameter and call sites verified ({len(includers)} includers, {len(units)} preprocessed units, "
      f"{len(PLANTED)} planted textual and {len(EXPANDED) + len(PROFILED)} planted expansion bypasses, "
      f"{len(BUILD_SCRIPTS)} reviewed build scripts and {len(SCRIPTS)} planted build-script changes; "
      f"real tree {real_seconds:.1f}s, total {total_seconds:.1f}s)")
