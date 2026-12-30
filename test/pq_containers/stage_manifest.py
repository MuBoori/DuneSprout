"""The Linux OCaml stage manifest: parse, compare with its pin, and bind it to the checkout's sources.

A stage volume `fw-pq-stage-<revision[:12]>-<profile>` (label
`framework.fixture.pq-containers.artifact=stage`) holds `stage-manifest.json`,
written by the stage build (build_stage.py) from inside the offline container. It
records the source revision, the SHA-256 of the streamed `git archive`, the
source digest of that revision, the exclusion list the digest was taken with,
the installed packages, the toolchain versions, the non-SSL libpq and the digests
of the installed helper, relay and probes. The volume is sealed like the native
volume, so its manifest is read only after the whole-tree check passed.

Fix round 2, I-1, and fix round 4 (spec Amendment 6): the build streams the
whole `git archive <revision>` and runs dune at its root, so the stage is bound
to the whole revision tree minus an explicit list of record files (EXCLUDED),
the files that hold the stage pins and their evidence. The source digest is the
SHA-256 over a header naming the format and EXCLUDED, then one
`<mode> <type> <object id>\t<path>` line per tree entry that is not a regular
file at an EXCLUDED path (see bound_entries). Links and gitlinks are never
excluded. Documentation, .github/ and every other path are bound, so any commit
that changes another path than the record files needs a new stage.

Fix rounds 3 and 4: the binder does not model all of dune, so it refuses
(`stage_source_unmodelled`, see check_modelled) a tree using what it cannot
follow, instead of guessing: an `include`, a `chdir`, an `env-vars` value with a path, a
string escape other than `\n` and `\"`, an OCaml-syntax dune file or any `(*`
(fix round 6), a `%{...}` variable outside a short
list of modelled forms, a `%{lib:...}` file part with a directory, a read
(`%{read...}`, `(:include ...)`) of a committed file or outside a flag field, an
absolute or out-of-tree path, a glob in a directory part, a block comment, an
unparsable dune file, and a link that names a directory, a dune-family file, a
record file or a path outside the tree. Because the record files are not bound,
a stanza that can produce a file must not name or cover one either (a word
holding a record's name, or a glob, directory, tree, subdir or include_subdirs
whose scope holds one), nor depend on an alias, whose actions may read one (fix
round 5); only alias-only rules, alias and cram stanzas, which build nothing the
stage installs, may name them.

At use, all of these must hold, or the stage is refused (never skipped):
- HEAD is readable (`stage_revision_unknown` otherwise);
- the manifest's exclusion list is EXCLUDED (`stage_revision_mismatch`);
- the stage revision is in the checkout (`stage_revision_unknown`) and its source
  digest is the manifest's (`stage_revision_mismatch`);
- the source digest at HEAD is the manifest's (`stage_revision_mismatch`);
- the working tree, written into a temporary index and object store with every
  file listed (ignored files included, except inside directories whose name
  starts with `.` or `_`, which dune skips) and hashed as raw bytes, has the
  source digest of HEAD (`stage_source_dirty`, fix round 2, M-1; fix round 3,
  M-a and M-b). Index flags (skip-worktree, assume-unchanged), ignore rules and
  clean, text, eol, ident or encoding attributes therefore cannot hide a change,
  and the checkout's own index and objects are never written;
- no dune-family file or link of HEAD, of the stage revision or of the working
  tree uses a construct the binder does not model (`stage_source_unmodelled`).
A commit that changes only the two record files keeps the stage valid; any other
commit refuses it.

Fix round 6 (spec Amendment 7): the stage build removes the record files from
the extracted archive before any build step and verifies their absence (before
the build, before dune runs and after the last build step), so the tree dune
sees is exactly the bound tree and no build construct can read a record; the
manifest records this as `source_records_absent` (EXCLUDED). The refusals above
remain as defence in depth.
"""
import hashlib
import json
import os
from pathlib import Path
import posixpath
import re
import stat
import subprocess
import tempfile

# Fix round 6 (spec Amendment 7): the manifest records that the build removed
# the record files from the extracted tree and verified their absence.
SCHEMA_VERSION = 5
DIGEST_FORMAT = "framework-stage-source-digest 3"
MANIFEST = "stage-manifest.json"
STAGE = "/opt/framework-stage"
VOLUME_PREFIX = "fw-pq-stage-"
ARTIFACT_LABEL = ("framework.fixture.pq-containers.artifact", "stage")
PROFILES = ("dev", "release")
PACKAGES = ("framework-core", "framework-db", "framework-db-pq", "framework-db-pq-wal", "framework-db-pq-server")
# Fix round 4 (spec Amendment 6): the only paths a stage is not bound to, the
# record files written after a stage is built: the verification record and the
# pins. No dune-family file may make a producing stanza read them (check_modelled).
EXCLUDED = ("docs/verification/pq-postgres-private-docker.md", "test/pq_containers/artifacts.json")
# Installed paths are under prefix/ in the volume (see build_stage.BUILD_SCRIPT).
DIGESTS = ("helper", "relay", "pack_generation", "deployment_probe", "relay_bridge_probe", "sql_bridge_probe",
           "router_probe", "generation_probe", "driver_probe", "standby_reader_probe", "standby_fence_probe",
           "tenant_standby_probe", "router_bridge_probe")
OCAML = "5.5.2"
BINDING = "5.4.0+framework1"
LIBPQ = "15.20"
_REVISION = re.compile(r"[0-9a-f]{40}")
_SHA256 = re.compile(r"[0-9a-f]{64}")
_OBJECT = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
_KEYS = {"schema_version", "profile", "revision", "source_digest", "source_exclusions", "source_records_absent",
         "archive_sha256",
         "packages", "ocaml", "dune", "postgresql_binding", "libpq", "digests"}
_GIT_PATH = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
# Files dune or git archive read by name wherever they are: a link may not carry such a name.
_BUILD_FILE = re.compile(r"dune|dune-project|dune-file|dune-workspace(\..*)?|dune\.inc|\.gitattributes|\.gitmodules"
                         r"|.*\.opam|.*\.opam\.template")
# A dune-family file: checked by check_modelled.
_DUNE_FILE = re.compile(r"dune|dune-file|dune\.inc|dune-project|dune-workspace(\..*)?")
_VARIABLE = re.compile(r"%\{([A-Za-z0-9_-]+)(?::([^{}]*))?\}")
_ROOT_VARIABLE = re.compile(r"%\{(?:project_root|workspace_root)\}")
_GLOB = re.compile(r"[*?\[{]")
# Fix round 2, M-1, and fix round 3, M-a: dune does not descend into a directory
# whose name starts with "." or "_" unless told to, so ignored files inside one
# are not listed. Files are: dune compiles `_x.ml` in a directory it reads.
_DUNE_SKIPPED = (":(exclude,glob)**/.*/**", ":(exclude,glob)**/_*/**")
# Fix round 3, I-1: the dune syntax the binder models (check_modelled).
_DUNE_TEXT = re.compile(r"[\x20-\x7e\t\n\r\f]*")
_DUNE_SPACE = " \t\n\r\f"
_STRING_ESCAPES = {"n": "\n", '"': '"'}
_ANY_VARIABLE = re.compile(r"%\{")
_ROOTS = ("project_root", "workspace_root")
# Expand to ".o", ".a" or ".so": allowed at the end of a word, where the stem binds `stem.*`.
_SUFFIXES = ("ext_obj", "ext_lib", "ext_dll")
# Expand to a target, a declared dependency, a compiler or a word: allowed only as a whole word.
_WHOLE_WORD = ("target", "targets", "deps", "ocamlc", "cc", "system")
# Take a literal argument the binder binds (dep, exe, cmi) or that names no source path.
_LITERAL = ("dep", "exe", "cmi", "bin", "lib", "lib-available")
_PATH_ARGUMENT = ("dep", "exe", "cmi")
# Fix round 4, I-2: their argument names an installed file or a library, never a path.
_NAME_ARGUMENT = ("bin", "lib", "lib-available")
_READS = ("read", "read-lines", "read-strings")
# Fix round 4, I-4: a read (`%{read...}`, `(:include ...)`) is modelled only in
# a field that passes flags to a compiler or linker, never in deps or an action.
_FLAG_FIELDS = ("flags", "ocamlc_flags", "ocamlopt_flags", "link_flags", "library_flags", "c_flags", "cxx_flags",
                "c_library_flags")
_NOT_FLAGS = ("rule", "action", "deps")
# Fix round 4, I-3: an env-vars value may hold no path or separator character.
_ENV_VALUE = re.compile(r"[A-Za-z0-9_+-]*")
_ENV_EMPTY_DEFAULT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
_OCAML_BIN_TOOL = re.compile(r"(?:/[A-Za-z0-9_+-][A-Za-z0-9_.+-]*)?")
_LINK_HOPS = 40
# Fix round 6: dune_file_script.mll in dune 3.25 (`is_script`) matches exactly this prefix of the file.
_OCAML_MARKER = "(* -*- tuareg -*- *)"
_HONEST = ("-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false", "-c", "core.ignoreStat=false",
           "-c", "core.splitIndex=false", "-c", "core.sparseCheckout=false", "-c", "index.sparse=false")


class StageError(Exception):
    """stage_manifest_invalid, stage_pin_mismatch, stage_revision_mismatch, stage_revision_unknown,
    stage_source_dirty or stage_source_unmodelled."""

    def __init__(self, reason, detail=""):
        super().__init__(reason)
        self.reason = reason
        self.detail = detail


def _invalid(detail):
    raise StageError("stage_manifest_invalid", detail)


def parse(text):
    """The manifest as a dict, or StageError(stage_manifest_invalid)."""
    try:
        record = json.loads(text)
    except ValueError:
        _invalid("not JSON")
    if not isinstance(record, dict) or set(record) != _KEYS:
        _invalid("unexpected keys")
    if record["schema_version"] != SCHEMA_VERSION:
        _invalid("schema_version")
    if record["profile"] not in PROFILES:
        _invalid("profile")
    if not isinstance(record["revision"], str) or not _REVISION.fullmatch(record["revision"]):
        _invalid("revision")
    for key in ("archive_sha256", "source_digest"):
        if not isinstance(record[key], str) or not _SHA256.fullmatch(record[key]):
            _invalid(key)
    if record["source_exclusions"] != list(EXCLUDED):
        _invalid("source_exclusions")
    if record["source_records_absent"] != list(EXCLUDED):
        _invalid("source_records_absent")
    if record["packages"] != list(PACKAGES):
        _invalid("packages")
    if record["ocaml"] != OCAML or record["postgresql_binding"] != BINDING or not isinstance(record["dune"], str):
        _invalid("toolchain")
    libpq = record["libpq"]
    if (not isinstance(libpq, dict) or set(libpq) != {"version", "ssl", "sha256"} or libpq["version"] != LIBPQ
            or libpq["ssl"] is not False or not _SHA256.fullmatch(str(libpq["sha256"]))):
        _invalid("libpq")
    digests = record["digests"]
    if (not isinstance(digests, dict) or set(digests) != set(DIGESTS)
            or not all(isinstance(v, str) and _SHA256.fullmatch(v) for v in digests.values())):
        _invalid("digests")
    return record


def git_env(extra=None):
    """A scrubbed environment for git: no GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE or other inherited
    override. `extra` adds the caller's own (the temporary index of worktree_digest)."""
    env = {"PATH": _GIT_PATH, "HOME": os.environ.get("HOME", "/"), "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1"}
    env.update(extra or {})
    return env


def git(root, *argv, text=True, timeout=60, env=None, data=None):
    """Run git against `root` with git_env(env). Returns the CompletedProcess; never raises on a git failure."""
    try:
        return subprocess.run(["git", "-C", str(root), *argv], capture_output=True, text=text, timeout=timeout,
                              env=git_env(env), input=data)
    except (OSError, subprocess.SubprocessError) as error:
        return subprocess.CompletedProcess(argv, 128, "" if text else b"", str(error) if text else b"")


def default_root():
    return Path(__file__).resolve().parents[2]


def head_revision(root=None):
    """The checkout's HEAD commit, or None."""
    found = git(root or default_root(), "rev-parse", "--verify", "HEAD^{commit}", timeout=20)
    value = found.stdout.strip()
    return value if found.returncode == 0 and _REVISION.fullmatch(value) else None


def tree_entries(root, treeish, env=None):
    """[(mode, type, object id, path)] of every blob, link and gitlink of `treeish`, or None."""
    found = git(root, "ls-tree", "-r", "-z", "--full-tree", treeish, "--", text=False, timeout=60, env=env)
    if found.returncode:
        return None
    entries = []
    for record in found.stdout.split(b"\0"):
        if not record:
            continue
        meta, _, path = record.partition(b"\t")
        fields = meta.decode("ascii", "replace").split()
        if len(fields) != 3 or not _OBJECT.fullmatch(fields[2]):
            return None
        entries.append((fields[0], fields[1], fields[2], path.decode("utf-8", "surrogateescape")))
    return entries


def blobs(root, ids, env=None):
    """{object id: bytes} for blob ids, read in one `git cat-file --batch`, or None."""
    ids = sorted(set(ids))
    if not ids:
        return {}
    found = git(root, "cat-file", "--batch", text=False, timeout=60, env=env, data=("\n".join(ids) + "\n").encode())
    if found.returncode:
        return None
    out, at, contents = found.stdout, 0, {}
    for _ in ids:
        newline = out.find(b"\n", at)
        fields = out[at:newline].decode("ascii", "replace").split()
        if len(fields) != 3 or fields[1] != "blob":
            return None
        size = int(fields[2])
        contents[fields[0]] = out[newline + 1:newline + 1 + size]
        at = newline + 1 + size + 1
    return contents


def _excluded_prefix(path, exclusions):
    return any(path == item or (item.endswith("/") and path.startswith(item)) for item in exclusions)


def _within(path, directory):
    return directory == "" or path == directory or path.startswith(directory + "/")


def _resolve(directory, token):
    """A dune token as a root-relative path, or None when it is not a path inside the tree.

    Fix round 5, I-1: an empty token is `directory` itself, and a root variable
    alone or followed by `/` is the root, never "no path".
    """
    if token.startswith("\0"):
        token, directory = token[1:].lstrip("/"), ""
    if token.startswith("/") or "%{" in token or "\0" in token:
        return None
    path = posixpath.normpath(posixpath.join(directory, token))
    if path == ".":
        return ""
    return None if path == ".." or path.startswith("../") else path


class _Unmodelled(Exception):
    """A construct of a dune-family file or link the binder does not model."""


def _sexps(text):
    """The top-level stanzas of a dune file as nested lists of atoms, strings decoded.

    Fix round 3, I-1 and M-c: raises _Unmodelled for a file that does not parse
    and for syntax the binder does not follow, instead of guessing what it names:
    a character other than printable ASCII, tab or a line end, a string escape
    other than `\\n` and `\\"` (so no `\\x2e`, `\\047`, line continuation or `"\\|`
    block string), a backslash outside a string and a `#|` block comment. A `#;`
    datum comment is read as if it were not commented, so the datum still counts.
    Fix round 6 (spec Amendment 7): dune runs a `dune` file that starts with
    `(* -*- tuareg -*- *)` as an OCaml program, which an s-expression reader
    would see as a comment-hidden atom; such a file, and any dune-family file
    holding `(*` anywhere, is refused.
    """
    if not _DUNE_TEXT.fullmatch(text):
        raise _Unmodelled("a character other than printable ASCII, tab or a line end")
    if text.startswith(_OCAML_MARKER):
        raise _Unmodelled("an OCaml-syntax dune file (it starts with the tuareg marker)")
    if "(*" in text:
        raise _Unmodelled("'(*', an OCaml comment opener (OCaml-syntax dune files are not modelled)")
    stack, at, size = [[]], 0, len(text)
    while at < size:
        char = text[at]
        if char == ";":
            newline = text.find("\n", at)
            at = size if newline < 0 else newline + 1
        elif char in _DUNE_SPACE:
            at += 1
        elif char == "(":
            stack.append([])
            at += 1
        elif char == ")":
            if len(stack) == 1:
                raise _Unmodelled("an unbalanced parenthesis: the file does not parse")
            done = stack.pop()
            stack[-1].append(done)
            at += 1
        elif char == '"':
            decoded, end = [], at + 1
            while end < size and text[end] != '"':
                if text[end] == "\\":
                    escape = text[end + 1:end + 2]
                    if escape not in _STRING_ESCAPES:
                        raise _Unmodelled(f"the string escape \\{escape!r} is not modelled")
                    decoded.append(_STRING_ESCAPES[escape])
                    end += 2
                else:
                    decoded.append(text[end])
                    end += 1
            if end >= size:
                raise _Unmodelled("an unterminated string: the file does not parse")
            stack[-1].append("".join(decoded))
            at = end + 1
        elif text.startswith("#;", at):
            at += 2
        else:
            end = at
            while end < size and text[end] not in _DUNE_SPACE and text[end] not in '();"':
                end += 1
            atom = text[at:end]
            if "\\" in atom:
                raise _Unmodelled("a backslash outside a string")
            if "#|" in atom or "|#" in atom:
                raise _Unmodelled("a block comment")
            stack[-1].append(atom)
            at = end
    if len(stack) != 1:
        raise _Unmodelled("an unclosed parenthesis: the file does not parse")
    return stack[0]


def _atoms(sexp):
    if isinstance(sexp, str):
        yield sexp
        return
    for item in sexp:
        yield from _atoms(item)


def _lists(sexp):
    if isinstance(sexp, list):
        yield sexp
        for item in sexp:
            yield from _lists(item)


# An alias-only rule (no target, no output form, no promotion) and the alias and
# cram stanzas produce no file, so nothing they read can reach a built or
# installed artifact: `(rule (alias runtest) (deps (source_tree ..)) ...)` does
# not bind the whole tree.
_PRODUCES = {"target", "targets", "with-stdout-to", "with-stderr-to", "with-outputs-to", "copy", "copy#",
             "write-file", "promote", "promote-until-clean", "mode", "fallback"}


def _produces_nothing(stanza):
    head = stanza[0] if stanza and isinstance(stanza[0], str) else None
    if head in ("alias", "cram"):
        return True
    if head != "rule":
        return False
    fields = [f for f in stanza[1:] if isinstance(f, list) and f and isinstance(f[0], str)]
    atoms = list(_atoms(stanza))
    return (any(f[0] == "alias" for f in fields) and not _PRODUCES.intersection(atoms)
            and not any("%{target" in atom for atom in atoms))


def _tokens(atom):
    """(candidate, plain) for every path-like candidate in a dune atom: each whitespace-separated word
    with its %{...} forms removed (a root variable kept as "\0"), the text after each `=` or `,` in it,
    and the argument of each %{form:argument} (not plain). Fix round 5: a word that held only variables
    (`%{deps}`) names no path of its own, an option word (`--path=x`) only the text after its `=`, and an
    empty or blank atom (`""`) names the directory."""
    if not atom.strip():
        yield "", True
    for piece in atom.split():
        for match in _VARIABLE.finditer(piece):
            if match.group(2) is not None:
                yield _ROOT_VARIABLE.sub("\0", match.group(2)), False
        word = _VARIABLE.sub("", _ROOT_VARIABLE.sub("\0", piece))
        if word and not (word.startswith("-") and "=" in word):
            yield word, True
        for part in re.split(r"[=,]", word)[1:]:
            if part:
                yield part, True


def _path_word(directory, word):
    """Refuse a path-like word that leaves the tree or globs a directory part."""
    if word.startswith("\0"):
        if word[1:2] not in ("", "/"):
            raise _Unmodelled(f"a root variable followed by {word[1:]!r} rather than `/`")
        directory, word = "", word[1:].lstrip("/")
    elif word.startswith("/"):
        raise _Unmodelled(f"the absolute path {word!r}")
    path = posixpath.normpath(posixpath.join(directory, word)) if word else directory
    if path == ".." or path.startswith("../"):
        raise _Unmodelled(f"the path {word!r} leaves the tree")
    glob = _GLOB.search(word)
    if glob and "/" in word[glob.start():]:
        raise _Unmodelled(f"the glob {word!r} has a pattern in a directory part")


def _check_word(directory, piece, named, paths, flag=False, env_names=frozenset()):
    """Refuse a word holding a %{...} form the binder does not model, or a path it cannot follow.

    A variable is accepted only where its expansion cannot name a source path
    the binder does not see: a root variable at the start (resolved from the
    root); ext_obj, ext_lib or ext_dll at the end (the stem binds `stem.*`);
    target, targets, deps, ocamlc, cc, system or a named dependency of the same
    stanza as the whole word; `%{ocaml_bin}` alone or followed by `/tool`;
    `%{env:NAME=}` with an empty default, when no env-vars field sets NAME; and
    dep, exe, cmi, bin, lib or lib-available with a literal argument at the end
    of the word, after nothing or a `/` (a dep, exe or cmi argument is bound; a
    bin, lib or lib-available argument must hold no `/` and no `..`, fix round 4,
    I-2). `%{read...:file}` is accepted only in a flag field (`flag`, fix round 4,
    I-4) and for a file that is not in the tree (a rule target, whose rule is bound).
    """
    starts = [match.start() for match in _ANY_VARIABLE.finditer(piece)]
    matches = list(_VARIABLE.finditer(piece))
    if [match.start() for match in matches] != starts:
        raise _Unmodelled(f"the word {piece!r} holds a malformed or nested %{{...}}")
    outside = False
    for match in matches:
        name, argument = match.group(1), match.group(2)
        first, last = match.start() == 0, match.end() == len(piece)
        if argument is None:
            accepted = ((name in _ROOTS and first) or (name in _SUFFIXES and last)
                        or ((name in _WHOLE_WORD or name in named) and first and last)
                        or (name == "ocaml_bin" and first and _OCAML_BIN_TOOL.fullmatch(piece[match.end():])))
            outside = outside or name == "ocaml_bin"
        elif name == "env":
            accepted = bool(_ENV_EMPTY_DEFAULT.fullmatch(argument)) and argument[:-1] not in env_names
        elif name in _READS and not flag:
            raise _Unmodelled(f"{match.group(0)!r} outside a flag field reads what the binder does not see")
        elif name in _LITERAL or name in _READS:
            accepted = last and (first or piece[match.start() - 1] == "/")
            if accepted and name in _NAME_ARGUMENT and ("/" in argument or ".." in argument):
                raise _Unmodelled(f"the {match.group(0)!r} argument holds a directory or `..`")
            if accepted and (name in _PATH_ARGUMENT or name in _READS):
                _path_word(directory, _ROOT_VARIABLE.sub("\0", argument))
            if accepted and name in _READS and _resolve(directory, _ROOT_VARIABLE.sub("\0", argument)) in paths:
                raise _Unmodelled(f"%{{{name}:{argument}}} reads a committed file whose contents are not scanned")
        else:
            accepted = False
        if not accepted:
            raise _Unmodelled(f"the variable {match.group(0)!r} in the word {piece!r} is not modelled")
    if not outside:
        _path_word(directory, _VARIABLE.sub("", _ROOT_VARIABLE.sub("\0", piece)))


def _walk(sexp, heads=()):
    """(atom, heads) for every atom of `sexp`, `heads` holding the head atom of each enclosing list."""
    if isinstance(sexp, str):
        yield sexp, heads
        return
    head = sexp[0] if sexp and isinstance(sexp[0], str) else None
    for item in sexp:
        yield from _walk(item, heads + (head,))


def _in_flags(heads):
    return any(h in _FLAG_FIELDS for h in heads) and not any(h in _NOT_FLAGS for h in heads)


def _check_stanza(directory, stanza, paths, env_names=frozenset()):
    named = {form[0][1:] for form in _lists(stanza)
             if form and isinstance(form[0], str) and form[0].startswith(":") and len(form[0]) > 1}
    for form in _lists(stanza):
        head = form[0] if form and isinstance(form[0], str) else None
        if head in ("include", "dynamic_include"):
            raise _Unmodelled(f"an ({head} ...) whose contents are not scanned")
        if head == "chdir":
            raise _Unmodelled("a (chdir ...), which re-bases the paths the binder resolves")
        if head == "env-vars":
            for item in form[1:]:
                if (not isinstance(item, list) or len(item) != 2 or not all(isinstance(x, str) for x in item)
                        or not _ENV_VALUE.fullmatch(item[1])):
                    raise _Unmodelled("an (env-vars ...) value with a path or separator character")
    for form, heads in _forms(stanza):
        if form[0] == ":include":
            if len(form) != 2 or not isinstance(form[1], str):
                raise _Unmodelled("an (:include ...) of something other than one file")
            if not _in_flags(heads):
                raise _Unmodelled("an (:include ...) outside a flag field reads what the binder does not see")
            if _resolve(directory, _ROOT_VARIABLE.sub("\0", form[1])) in paths:
                raise _Unmodelled(f"(:include {form[1]}) reads a committed file whose contents are not scanned")
    named.discard("include")
    for atom, heads in _walk(stanza):
        flag = _in_flags(heads)
        for piece in atom.split():
            _check_word(directory, piece, named, paths, flag, env_names)


def _forms(sexp, heads=()):
    """(list, heads of the lists enclosing it) for every list of `sexp` with an atom head."""
    if isinstance(sexp, list):
        head = sexp[0] if sexp and isinstance(sexp[0], str) else None
        if head is not None:
            yield sexp, heads
        for item in sexp:
            yield from _forms(item, heads + (head,))


def _env_names(stanzas):
    """The variables any env-vars field sets."""
    return {item[0] for stanza in stanzas for form in _lists(stanza)
            if form and form[0] == "env-vars" for item in form[1:] if isinstance(item, list) and item
            and isinstance(item[0], str)}


def _record_refusal(directory, stanza, exclusions):
    """Why a stanza that can produce a file names or covers a record file (EXCLUDED), or None.

    Fix round 4 (Amendment 6): the record files are not bound, so nothing the
    stage builds may read them. A producing stanza is refused when an atom holds
    a record's file name (in any case, with its %{...} forms removed), or when a
    path it names (_references) is a record, its stem, or a directory, glob,
    tree (source_tree, glob_files_rec, source_trees, dirs), subdir or
    include_subdirs scope that holds one (a subdir stanza's own stanzas are
    checked from its directory). Paths are compared in lower case. Only the
    root itself as a `run` argument after the program is not counted (see
    _references); the root as any other word, a root variable alone, an empty
    glob prefix and a `(source_tree ..)` or subdir scope at the root are.
    """
    if isinstance(stanza, list) and stanza and stanza[0] == "subdir":
        place = stanza[1] if len(stanza) > 1 and isinstance(stanza[1], str) else None
        target = None if place is None or _GLOB.search(place) else _resolve(directory, place)
        if target is None:
            return "is a subdir stanza the binder cannot place"
        for record in exclusions:
            if _within(record.lower(), target.lower()):
                return f"covers the record file {record}"
        return next(filter(None, (_record_refusal(target, inner, exclusions) for inner in stanza[2:])), None)
    if not isinstance(stanza, list) or _produces_nothing(stanza):
        return None
    names = {posixpath.basename(item).lower() for item in exclusions} - {""}
    for atom in _atoms(stanza):
        for text in (atom.lower(), _VARIABLE.sub("", atom).lower()):
            if any(name in text for name in names):
                return f"names the record file {next(n for n in names if n in text)}"
    trees, flat, exact = (sorted(x.lower() for x in found) for found in _references(directory, [stanza]))
    for record in exclusions:
        low = record.lower()
        if (any(_within(low, t) for t in trees) or posixpath.dirname(low) in flat
                or any(_within(low, x) or (low.startswith(x + ".") and "/" not in low[len(x):]) for x in exact)):
            return f"covers the record file {record}"
    return None


def _alias_refusal(stanza):
    """Why a stanza that can produce a file depends on an alias, or None.

    Fix round 5, M-2: building such a stanza would run the alias's actions, which
    may read the record files (the runtest rules of test/pq_containers depend on
    artifacts.json). `(alias name)` is accepted only as a field of the stanza
    itself (a rule or copy_files attached to an alias), never inside deps or
    another field, and `alias_rec` nowhere. A subdir stanza's own stanzas are
    checked one by one.
    """
    if not isinstance(stanza, list) or not stanza:
        return None
    if stanza[0] == "subdir":
        return next(filter(None, (_alias_refusal(inner) for inner in stanza[2:])), None)
    if _produces_nothing(stanza):
        return None
    for form, heads in _forms(stanza):
        if form[0] == "alias_rec" or (form[0] == "alias" and len(heads) > 1):
            return f"depends on an ({form[0]} ...), whose actions the build would run"
    return None


def _link_refusal(path, links, directories, exclusions):
    """Why the link at `path` is not modelled, or None.

    A link must not be named like a dune-family, opam or .gitattributes file (dune
    would read its target as one), and must resolve, through the tree's own
    links, to a path in the tree that is not a directory (a token through a
    linked directory and `..` would leave the binder's lexical view) and is not
    under an EXCLUDED prefix.
    """
    if _BUILD_FILE.fullmatch(posixpath.basename(path)):
        return "a link named like a dune, opam or .gitattributes file"
    parts, pending, hops = [p for p in posixpath.dirname(path).split("/") if p], links[path].split("/"), 0
    if links[path].startswith("/"):
        return "an absolute link"
    while pending:
        part = pending.pop(0)
        if part in ("", "."):
            continue
        if part == "..":
            if not parts:
                return "a link out of the tree"
            parts.pop()
            continue
        parts.append(part)
        here = "/".join(parts)
        if here in links:
            hops += 1
            if hops > _LINK_HOPS or links[here].startswith("/"):
                return "a link loop or an absolute link"
            parts.pop()
            pending = links[here].split("/") + pending
    final = "/".join(parts)
    if final == "" or final in directories:
        return "a link to a directory"
    if _excluded_prefix(final, exclusions) or any(item.startswith(final + "/") for item in exclusions):
        return f"a link to {final}, under an excluded prefix"
    return None


def check_modelled(dune_texts, links=None, paths=(), exclusions=None):
    """Refuse (StageError stage_source_unmodelled) a tree the binder does not model.

    `dune_texts` maps the path of every dune-family file to its text, `links`
    every link to its target text, and `paths` holds every path of the tree.
    Each dune-family file must parse and use only the syntax and the variables
    _sexps and _check_word accept, and no `include`, `chdir` or env-vars value
    holding a path; no stanza that can produce a file may name or cover a record
    file (_record_refusal); each link must pass _link_refusal. Fix rounds 3 and
    4: fail closed on what is not modelled.
    """
    exclusions = EXCLUDED if exclusions is None else exclusions
    links, paths = links or {}, set(paths)
    parsed = {}
    for path in sorted(dune_texts):
        try:
            parsed[path] = _sexps(dune_texts[path])
        except _Unmodelled as error:
            raise StageError("stage_source_unmodelled", f"{path}: {error}") from None
    env_names = frozenset(_env_names([stanza for stanzas in parsed.values() for stanza in stanzas]))
    for path in sorted(parsed):
        directory = posixpath.dirname(path)
        try:
            for stanza in parsed[path]:
                stanza = stanza if isinstance(stanza, list) else [stanza]
                _check_stanza(directory, stanza, paths, env_names)
                refusal = _alias_refusal(stanza) or _record_refusal(directory, stanza, exclusions)
                if refusal:
                    raise _Unmodelled(f"a stanza that can produce a file {refusal}")
        except _Unmodelled as error:
            raise StageError("stage_source_unmodelled", f"{path}: {error}") from None
    directories = {posixpath.dirname(p) for p in paths}
    directories |= {d for p in list(directories) for d in _ancestors(p)}
    for path in sorted(links):
        refusal = _link_refusal(path, links, directories, exclusions)
        if refusal:
            raise StageError("stage_source_unmodelled", f"{path}: {refusal}")
    return parsed


def _ancestors(path):
    while path:
        path = posixpath.dirname(path)
        yield path


# Fix round 5, I-1 and M-1: forms whose arguments are whole trees: a dependency
# (`source_tree`, `glob_files_rec`) or an install field (`source_trees`, `dirs`).
_TREE_HEADS = ("source_tree", "glob_files_rec", "source_trees", "dirs")


def _positions(sexp, heads=(), index=0):
    """(atom, heads of the lists enclosing it, its index in its own list) for every atom of `sexp`."""
    if isinstance(sexp, str):
        yield sexp, heads, index
        return
    head = sexp[0] if sexp and isinstance(sexp[0], str) else None
    for at, item in enumerate(sexp):
        yield from _positions(item, heads + (head,), at)


def _references(directory, stanzas):
    """(trees, flat directories, exact paths) that the producing stanzas of one dune file name.

    Each candidate (_tokens) is resolved from `directory`, an empty one or a root
    variable alone being the directory or the root (fix round 5, I-1). A glob
    names its directory, taken lexically from the text before the last `/` ahead
    of the pattern: flat for a pattern, a tree for `**` or inside a source_tree,
    glob_files_rec, source_trees or dirs form (M-1). A word without a glob names
    its path, and every path below it is covered (_record_refusal).
    Only the root itself as an argument of `run` after the program (the real
    tree's `--build-root ../..` and `--build-root %{workspace_root}`) is not
    counted: it is handed to the program, and dune copies no file for it.
    """
    trees, flat, exact = set(), set(), set()
    for stanza in stanzas:
        if not isinstance(stanza, list) or _produces_nothing(stanza):
            continue
        if stanza and stanza[0] == "include_subdirs":
            trees.add(directory)
        for atom, heads, index in _positions(stanza):
            if index == 0 and len(heads) == 1:
                continue  # the stanza's own keyword (`test`, `rule`), never a path
            whole = any(h in _TREE_HEADS for h in heads)
            argument = heads[-1:] == ("run",) and index >= 2
            for token, plain in _tokens(atom):
                glob = _GLOB.search(token)
                if glob:
                    prefix = token[:glob.start()]
                    resolved = _resolve(directory, prefix.rpartition("/")[0] if "/" in prefix else "")
                    if resolved is not None:
                        (trees if whole or "**" in token else flat).add(resolved)
                    continue
                resolved = _resolve(directory, token)
                if resolved is None or (resolved == "" and argument and plain):
                    continue
                exact.add(resolved)
    return trees, flat, exact


def bound_entries(entries, dune_texts, exclusions=None, links=None):
    """The entries a stage is bound to: every entry but a regular file at an EXCLUDED path.

    `dune_texts` maps the path of every dune-family file of the tree to its text
    and `links` every link to its target text. The tree is first refused when the
    binder does not model it (check_modelled), which includes any producing
    stanza that names or covers a record file. Fix round 4 (Amendment 6): no
    directory is excluded and no entry is bound again by reference.
    """
    exclusions = EXCLUDED if exclusions is None else exclusions
    links = dict(links or {})
    for entry in entries:
        if entry[0] == "120000" and entry[3] not in links:
            raise StageError("stage_source_unmodelled", f"{entry[3]}: a link whose target was not read")
    check_modelled(dune_texts, links, [e[3] for e in entries], exclusions)
    return [e for e in entries if not (e[0] in ("100644", "100755") and e[3] in exclusions)]


def _bound(root, treeish, env=None):
    entries = tree_entries(root, treeish, env)
    if entries is None:
        return None
    dune = {e[3]: e[2] for e in entries
            if e[0] != "120000" and e[1] == "blob" and _DUNE_FILE.fullmatch(posixpath.basename(e[3]))}
    links = {e[3]: e[2] for e in entries if e[0] == "120000"}
    contents = blobs(root, [*dune.values(), *links.values()], env)
    if contents is None:
        return None
    texts = {path: contents[oid].decode("utf-8", "replace") for path, oid in dune.items()}
    targets = {path: contents[oid].decode("utf-8", "surrogateescape") for path, oid in links.items()}
    return bound_entries(entries, texts, links=targets)


def bound_paths(root, treeish):
    """The paths of `treeish` a stage is bound to, or None. Raises StageError(stage_source_unmodelled)."""
    entries = _bound(root, treeish)
    return None if entries is None else [e[3] for e in entries]


def _digest(entries):
    lines = [DIGEST_FORMAT, "excluded " + json.dumps(list(EXCLUDED))]
    lines += [f"{mode} {kind} {oid}\t{path}" for mode, kind, oid, path in entries]
    return hashlib.sha256(("\n".join(lines) + "\n").encode("utf-8", "surrogateescape")).hexdigest()


def source_digest(root, treeish, env=None):
    """SHA-256 over DIGEST_FORMAT, EXCLUDED and every bound entry of `treeish` (a commit or tree), or None
    when it cannot be read. Raises StageError(stage_source_unmodelled) for a tree the binder does not model."""
    if not _OBJECT.fullmatch(treeish or ""):
        return None
    kind = git(root, "cat-file", "-t", treeish, timeout=20, env=env)
    if kind.returncode or kind.stdout.strip() not in ("commit", "tree"):
        return None
    entries = _bound(root, treeish + ("^{tree}" if kind.stdout.strip() == "commit" else ""), env)
    return None if entries is None else _digest(entries)


def worktree_digest(root):
    """The source digest of the working tree, or None.

    Fix round 2, M-1, and fix round 3, M-a and M-b: every file of the working
    tree is listed with `git ls-files --others` against an empty temporary index,
    first with the ignore rules (all files git does not ignore), then without
    them (the ignored ones too) except inside directories whose name starts with
    `.` or `_`, which dune does not read. Each regular file is hashed as raw
    bytes (`hash-object --no-filters`) and each link as its target text, so no
    clean filter, text, eol, ident or working-tree-encoding attribute runs or
    changes what is hashed, and the checkout's index flags are never read. New
    objects go to a temporary object directory; the checkout's objects are only
    read, as an alternate. A nested repository, a special file or a file name
    holding a newline yields None (refused, never skipped).
    """
    top = git(root, "rev-parse", "--show-toplevel", timeout=20)
    objects = git(root, "rev-parse", "--path-format=absolute", "--git-path", "objects", timeout=20)
    if top.returncode or objects.returncode or not top.stdout.strip() or not objects.stdout.strip():
        return None
    top = top.stdout.strip()
    with tempfile.TemporaryDirectory(prefix="fw-stage-index-") as scratch:
        env = {"GIT_INDEX_FILE": os.path.join(scratch, "index"),
               "GIT_OBJECT_DIRECTORY": os.path.join(scratch, "objects"),
               "GIT_ALTERNATE_OBJECT_DIRECTORIES": objects.stdout.strip()}
        os.mkdir(env["GIT_OBJECT_DIRECTORY"])
        listed = set()
        for argv in (("ls-files", "-z", "--others", "--exclude-standard", "--", "."),
                     ("ls-files", "-z", "--others", "--", ".", *_DUNE_SKIPPED)):
            found = git(top, *_HONEST, *argv, text=False, timeout=300, env=env)
            if found.returncode:
                return None
            listed.update(name for name in found.stdout.split(b"\0") if name)
        regular, records = [], []
        for name in sorted(listed):
            if name.endswith(b"/") or b"\n" in name:
                return None
            try:
                status = os.lstat(os.path.join(os.fsencode(top), name))
                if stat.S_ISLNK(status.st_mode):
                    target = os.readlink(os.path.join(os.fsencode(top), name))
                    linked = git(top, "hash-object", "-w", "--no-filters", "--stdin", text=False, timeout=60,
                                 env=env, data=target)
                    if linked.returncode:
                        return None
                    records.append((b"120000", linked.stdout.strip(), name))
                elif stat.S_ISREG(status.st_mode):
                    regular.append((b"100755" if status.st_mode & 0o100 else b"100644", name))
                else:
                    return None
            except OSError:
                return None
        if regular:
            hashed = git(top, "hash-object", "-w", "--no-filters", "--stdin-paths", text=False, timeout=300,
                         env=env, data=b"".join(name + b"\n" for _, name in regular))
            ids = hashed.stdout.split()
            if hashed.returncode or len(ids) != len(regular):
                return None
            records += [(mode, oid, name) for (mode, name), oid in zip(regular, ids)]
        if records:
            info = b"".join(b"%s %s\t%s\0" % record for record in records)
            if git(top, "update-index", "-z", "--index-info", text=False, timeout=120, env=env, data=info).returncode:
                return None
        tree = git(top, *_HONEST, "write-tree", timeout=60, env=env)
        if tree.returncode:
            return None
        return source_digest(top, tree.stdout.strip(), env)


def check_source(manifest, root=None):
    """Refuse a stage whose bound sources differ from the checkout's HEAD or working tree."""
    root = root or default_root()
    head = head_revision(root)
    if head is None:
        raise StageError("stage_revision_unknown", "HEAD could not be read")
    if manifest.get("source_exclusions") != list(EXCLUDED):
        raise StageError("stage_revision_mismatch", "the stage was bound with another exclusion list")
    at_stage = source_digest(root, manifest["revision"])
    if at_stage is None:
        raise StageError("stage_revision_unknown", f"stage revision {manifest['revision']} is not in the checkout")
    if at_stage != manifest["source_digest"]:
        raise StageError("stage_revision_mismatch",
                         f"the manifest's source digest is not that of stage revision {manifest['revision']}")
    current = source_digest(root, head)
    if current is None:
        raise StageError("stage_revision_unknown", "the sources could not be read at HEAD")
    if current != manifest["source_digest"]:
        raise StageError("stage_revision_mismatch",
                         f"stage {manifest['revision']} was built from other sources than HEAD {head}")
    working = worktree_digest(root)
    if working is None:
        raise StageError("stage_revision_unknown", "the working tree could not be read")
    if working != current:
        raise StageError("stage_source_dirty", "the working tree differs from HEAD in the bound sources")
    return head


def check_pin(manifest, pin):
    for key in ("revision", "profile", "source_digest", "source_exclusions", "source_records_absent", "archive_sha256",
                "digests"):
        if manifest[key] != pin.get(key):
            raise StageError("stage_pin_mismatch", f"{key} differs from artifacts.json")


def volume_name(revision, profile):
    if not _REVISION.fullmatch(revision or "") or profile not in PROFILES:
        raise ValueError("a stage volume needs a full revision and a known profile")
    return f"{VOLUME_PREFIX}{revision[:12]}-{profile}"


def volume_labels(engine, volume):
    """The volume's labels, or None when it does not exist."""
    found = engine.run("volume", "inspect", volume, check=False)
    if found.returncode:
        return None
    entries = json.loads(found.stdout or "[]")
    return (entries[0].get("Labels") or {}) if entries else None


def is_stage(engine, item):
    """A stage by its volume name or its artifact label. A caller's `kind` can add the check, never remove it."""
    volume = str(item.get("volume", ""))
    if item.get("kind") == "stage" or volume.startswith(VOLUME_PREFIX):
        return True
    labels = volume_labels(engine, volume) or {}
    return labels.get(ARTIFACT_LABEL[0]) == ARTIFACT_LABEL[1]


def read_manifest(engine, image_id, volume):
    """`stage-manifest.json` from a read-only, offline, capability-free container."""
    import engine as engine_module
    key, token = engine_module.new_label()
    result = engine.run("run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                        "--label", f"{key}={token}", *engine_module.HELPER_SECURITY,
                        "--mount", f"type=volume,src={volume},dst={STAGE},readonly",
                        "--entrypoint", "cat", image_id, f"{STAGE}/{MANIFEST}", check=False, timeout=60)
    if result.returncode:
        raise StageError("stage_manifest_invalid", "stage-manifest.json is unreadable")
    return result.stdout


def check_stage(engine, image_id, pin, root=None):
    """Sealed whole-tree check, then the manifest against its pin and the checkout. Returns the manifest."""
    engine.artifact(image_id, pin["name"], pin["volume"], pin["manifest"], pin["sha256"], sealed=True)
    manifest = parse(read_manifest(engine, image_id, pin["volume"]))
    check_pin(manifest, pin)
    check_source(manifest, root)
    return manifest
