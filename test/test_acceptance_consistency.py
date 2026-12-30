#!/usr/bin/env python3
"""Check that the acceptance inventory agrees with its Markdown rendering.

Rules checked for config/laravel-acceptance.json and docs/laravel-acceptance.md:

* Subsystem and acceptance IDs are unique and every status is planned,
  partial or complete.
* A partial or complete subsystem lists source and test evidence.  Every
  evidence path is a normalized repository-relative path that exists.
* A subsystem is complete iff all of its items are complete, otherwise partial
  if any item is partial or complete, otherwise planned.  The only exceptions
  are the explicit entries in PARTIAL_WITH_COMPLETE_ITEMS below.
* The Markdown has exactly one `### <id> · ` heading per subsystem, whose first
  paragraph starts with the matching **Planned.**, **Partial.** or **Complete.**
  marker, and no heading for an unknown subsystem.
* The Markdown has exactly one `- [ ] `<id>`` or `- [x] `<id>`` line per item,
  inside its subsystem's section, and no line for an unknown ID.  The box is
  checked iff the item is complete.  An open item starts with **Partial.** iff
  it is partial; planned and complete items carry no status marker.
* Paths linked from a subsystem's "Source evidence appears in" sentence and
  its "Tests appear in" or "Tests also appear in" sentence appear in the JSON
  source and tests lists respectively.

Negative controls run first on corrupted temporary copies; each must be
rejected with its expected diagnostic.
"""
import json
import os
import posixpath
import re
import shutil
import sys
import tempfile
from pathlib import Path

INVENTORY = "config/laravel-acceptance.json"
MARKDOWN = "docs/laravel-acceptance.md"
STATUSES = ("planned", "partial", "complete")
MARKERS = {"planned": "**Planned.**", "partial": "**Partial.**", "complete": "**Complete.**"}

# Subsystems that stay partial although every listed acceptance check is
# complete.  Each has subsystem-level continuation work recorded in
# docs/laravel-parity.md (and, where noted, its own section) that is not yet
# captured as an acceptance item, so the evidence does not support recording
# the subsystem complete.  Remove an entry when that work gains an item or the
# subsystem is reviewed complete; an entry that no longer applies is an error.
PARTIAL_WITH_COMPLETE_ITEMS = {
    "app": "deployment and upgrade qualification remain open (laravel-parity.md)",
    "query": "wider query operations remain open (laravel-parity.md); pgvector "
             "is qualified on PostgreSQL 19.0 only",
    "migrations": "further type conversions and wider extension-index support "
                  "remain open (laravel-parity.md)",
    "views": "broader template composition and context-specific rendering tests "
             "remain open (laravel-parity.md)",
    "events": "additional delivery backends and decoders for later plan versions "
              "remain open (subsystem section)",
    "utilities": "other plural rules, additional number formats and timestamp "
                 "formatting remain open (subsystem section); additional locale "
                 "profiles and formatting coverage (laravel-parity.md)",
    "models": "general-purpose casts, resources and general model bulk "
              "operations remain open (laravel-parity.md)",
}

ITEM_LINE = re.compile(r"^- \[( |x)\] `([^`]+)`(.*)$")
HEADING = re.compile(r"^### (\S+) · ")
LINK = re.compile(r"\]\(\.\./([^)#\s]+)\)")
# "Source evidence appears in ..." and "Tests (also) appear in ..." sentences.
EVIDENCE_SENTENCE = re.compile(r"(Source evidence|Tests(?: also)?) appears? in (.*?)(?:\.(?: |$))")


def expected_subsystem_status(items):
    statuses = [item["status"] for item in items]
    if statuses and all(status == "complete" for status in statuses):
        return "complete"
    if any(status in ("partial", "complete") for status in statuses):
        return "partial"
    return "planned"


def check_path(root, owner, path, errors):
    if (not isinstance(path, str) or not path or path.startswith("/")
            or posixpath.normpath(path) != path or path.split("/")[0] == ".."):
        errors.append(f"{owner}: evidence path {path!r} is not a normalized repository-relative path")
    elif not (root / path).exists():
        errors.append(f"{owner}: evidence path {path} does not exist")


def sections(lines):
    """Map each `### id · ` heading to its line range."""
    found = {}
    starts = [(n, HEADING.match(line).group(1)) for n, line in enumerate(lines)
              if HEADING.match(line)]
    for index, (start, sid) in enumerate(starts):
        end = starts[index + 1][0] if index + 1 < len(starts) else len(lines)
        end = next((n for n in range(start + 1, end) if lines[n].startswith("## ")), end)
        found.setdefault(sid, []).append((start, end))
    return found


def check(root, allow=PARTIAL_WITH_COMPLETE_ITEMS):
    root = Path(root)
    errors = []
    data = json.loads((root / INVENTORY).read_text(encoding="utf-8"))
    lines = (root / MARKDOWN).read_text(encoding="utf-8").splitlines()
    subsystems = data["subsystems"]

    seen_sub, seen_item = set(), {}
    for sub in subsystems:
        sid = sub["id"]
        if sid in seen_sub:
            errors.append(f"subsystem {sid}: duplicate ID")
        seen_sub.add(sid)
        if sub["status"] not in STATUSES:
            errors.append(f"subsystem {sid}: unknown status {sub['status']!r}")
        for item in sub["acceptance"]:
            if item["id"] in seen_item:
                errors.append(f"item {item['id']}: duplicate ID")
            seen_item[item["id"]] = sid
            if item["status"] not in STATUSES:
                errors.append(f"item {item['id']}: unknown status {item['status']!r}")

    for sid in sorted(set(allow) - seen_sub):
        errors.append(f"allow-list entry {sid}: no such subsystem")

    md_sections = sections(lines)
    for sid in sorted(set(md_sections) - seen_sub):
        errors.append(f"markdown: heading for unknown subsystem {sid}")
    md_items = {}
    for n, line in enumerate(lines):
        match = ITEM_LINE.match(line)
        if match:
            md_items.setdefault(match.group(2), []).append((n, match.group(1) == "x", match.group(3)))
    for iid in sorted(set(md_items) - set(seen_item)):
        errors.append(f"markdown: line for unknown acceptance ID {iid}")

    for sub in subsystems:
        sid, status, items = sub["id"], sub["status"], sub["acceptance"]
        evidence = sub.get("evidence") or {}
        source, tests = evidence.get("source") or [], evidence.get("tests") or []
        if status in ("partial", "complete") and not (source and tests):
            errors.append(f"subsystem {sid}: {status} without source and test evidence")
        for path in source + tests:
            check_path(root, f"subsystem {sid}", path, errors)

        expected = expected_subsystem_status(items)
        if sid in allow:
            if not (status == "partial" and expected == "complete"):
                errors.append(f"allow-list entry {sid}: stale (status {status}, items imply {expected})")
        elif status != expected:
            errors.append(f"subsystem {sid}: status {status} but its items imply {expected}")

        ranges = md_sections.get(sid, [])
        if len(ranges) != 1:
            errors.append(f"markdown: subsystem {sid} has {len(ranges)} headings, expected 1")
            continue
        start, end = ranges[0]
        body = [line for line in lines[start + 1:end]]
        first = next((line for line in body if line.strip()), "")
        marker = next((s for s, m in MARKERS.items() if first.startswith(m)), None)
        if marker != status:
            errors.append(f"markdown: subsystem {sid} is marked {marker} but the JSON says {status}")
        for line in body:
            for kind, sentence in EVIDENCE_SENTENCE.findall(line):
                listed, label = (source, "source") if kind == "Source evidence" else (tests, "tests")
                for path in LINK.findall(sentence):
                    if path not in listed:
                        errors.append(f"markdown: subsystem {sid} {label} link {path} is not in the JSON {label} list")

        for item in items:
            iid, istatus = item["id"], item["status"]
            entries = md_items.get(iid, [])
            if len(entries) != 1:
                errors.append(f"markdown: acceptance {iid} has {len(entries)} lines, expected 1")
                continue
            n, checked, rest = entries[0]
            if not start < n < end:
                errors.append(f"markdown: acceptance {iid} is outside the {sid} section")
            if checked != (istatus == "complete"):
                errors.append(f"markdown: acceptance {iid} checkbox is {'[x]' if checked else '[ ]'} "
                              f"but the JSON status is {istatus}")
            text = rest.strip()
            item_marker = next((s for s, m in MARKERS.items() if text.startswith(m)), None)
            if istatus == "complete" and item_marker is not None:
                errors.append(f"markdown: complete acceptance {iid} carries a {item_marker} marker")
            elif istatus == "partial" and item_marker != "partial":
                errors.append(f"markdown: partial acceptance {iid} lacks the **Partial.** marker")
            elif istatus == "planned" and item_marker is not None:
                errors.append(f"markdown: acceptance {iid} is marked {item_marker} but the JSON says planned")
    return errors


# Negative controls -----------------------------------------------------------

def copy_tree(root, target):
    data = json.loads((root / INVENTORY).read_text(encoding="utf-8"))
    for rel in (INVENTORY, MARKDOWN):
        (target / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / rel, target / rel)
    for sub in data["subsystems"]:
        evidence = sub.get("evidence") or {}
        for path in (evidence.get("source") or []) + (evidence.get("tests") or []):
            placeholder = target / path
            if (root / path).is_dir():
                placeholder.mkdir(parents=True, exist_ok=True)
            else:
                placeholder.parent.mkdir(parents=True, exist_ok=True)
                placeholder.touch()


def edit_json(target, change):
    path = target / INVENTORY
    data = json.loads(path.read_text(encoding="utf-8"))
    change({sub["id"]: sub for sub in data["subsystems"]}, data)
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")


def edit_markdown(target, old, new):
    path = target / MARKDOWN
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise AssertionError(f"negative control anchor {old!r} is not unique")
    path.write_text(text.replace(old, new), encoding="utf-8")


def item(subs, iid):
    sid = iid.rsplit("-", 1)[0]
    return next(entry for entry in subs[sid]["acceptance"] if entry["id"] == iid)


def set_item(iid, status):
    return lambda subs, _: item(subs, iid).__setitem__("status", status)


def set_sub(sid, status):
    return lambda subs, _: subs[sid].__setitem__("status", status)


def remove_first_test(target, sid):
    data = json.loads((target / INVENTORY).read_text(encoding="utf-8"))
    sub = next(entry for entry in data["subsystems"] if entry["id"] == sid)
    (target / sub["evidence"]["tests"][0]).unlink()


CONTROLS = [
    ("JSON item status disagrees with checkbox",
     lambda t: edit_json(t, set_item("postgres-01", "partial")),
     "acceptance postgres-01 checkbox is [x] but the JSON status is partial"),
    ("Markdown checkbox disagrees with JSON",
     lambda t: edit_markdown(t, "- [ ] `postgres-04`", "- [x] `postgres-04`"),
     "acceptance postgres-04 checkbox is [x] but the JSON status is partial"),
    ("missing evidence path",
     lambda t: remove_first_test(t, "postgres"),
     "subsystem postgres: evidence path test/"),
    ("evidence path escapes the repository",
     lambda t: edit_json(t, lambda subs, _: subs["postgres"]["evidence"]["source"].append("../outside.ml")),
     "evidence path '../outside.ml' is not a normalized repository-relative path"),
    ("partial subsystem with only planned items",
     lambda t: edit_json(t, set_sub("stores", "partial")),
     "subsystem stores: status partial but its items imply planned"),
    ("complete subsystem with open items",
     lambda t: edit_json(t, set_sub("postgres", "complete")),
     "subsystem postgres: status complete but its items imply partial"),
    ("planned subsystem with complete items",
     lambda t: edit_json(t, set_sub("composition", "planned")),
     "subsystem composition: status planned but its items imply partial"),
    ("stale allow-list entry",
     lambda t: (edit_json(t, set_item("app-01", "partial")),
                   edit_markdown(t, "- [x] `app-01`", "- [ ] `app-01`")),
     "allow-list entry app: stale"),
    ("unknown status value",
     lambda t: edit_json(t, set_item("stores-01", "done")),
     "item stores-01: unknown status 'done'"),
    ("missing Markdown line",
     lambda t: edit_markdown(t, "- [x] `postgres-03`", "- `postgres-03`"),
     "acceptance postgres-03 has 0 lines"),
    ("duplicate Markdown line",
     lambda t: edit_markdown(t, "- [x] `postgres-03`", "- [x] `postgres-03` copy\n- [x] `postgres-03`"),
     "acceptance postgres-03 has 2 lines"),
    ("Markdown line for unknown ID",
     lambda t: edit_markdown(t, "- [x] `postgres-03`", "- [ ] `postgres-99` extra\n- [x] `postgres-03`"),
     "line for unknown acceptance ID postgres-99"),
    ("subsystem marker disagrees with JSON",
     lambda t: edit_markdown(t, "### postgres · Database connections, transactions and PostgreSQL roles\n\n**Partial.**",
                                "### postgres · Database connections, transactions and PostgreSQL roles\n\n**Planned.**"),
     "subsystem postgres is marked planned but the JSON says partial"),
    ("item marker disagrees with JSON",
     lambda t: edit_markdown(t, "- [ ] `stores-01` ", "- [ ] `stores-01` **Partial.** "),
     "acceptance stores-01 is marked partial but the JSON says planned"),
    ("partial item without its marker",
     lambda t: edit_markdown(t, "- [ ] `postgres-04` **Partial.** ", "- [ ] `postgres-04` "),
     "partial acceptance postgres-04 lacks the **Partial.** marker"),
    ("marker on a complete item",
     lambda t: edit_markdown(t, "- [x] `postgres-01` ", "- [x] `postgres-01` **Partial.** "),
     "complete acceptance postgres-01 carries a partial marker"),
    ("Markdown source link absent from JSON",
     lambda t: edit_markdown(t, "Source evidence appears in [`lib/db/postgres.mli`](../lib/db/postgres.mli)",
                             "Source evidence appears in [`lib/db/bogus.mli`](../lib/db/bogus.mli), [`lib/db/postgres.mli`](../lib/db/postgres.mli)"),
     "subsystem postgres source link lib/db/bogus.mli is not in the JSON source list"),
    ("Markdown evidence link absent from JSON",
     lambda t: edit_markdown(t, "Tests appear in [`test/test_postgres.ml`](../test/test_postgres.ml)",
                                "Tests appear in [`test/bogus.ml`](../test/bogus.ml), [`test/test_postgres.ml`](../test/test_postgres.ml)"),
     "subsystem postgres tests link test/bogus.ml is not in the JSON tests list"),
]


def run_controls(root):
    with tempfile.TemporaryDirectory(prefix="acceptance-consistency-") as scratch:
        baseline = Path(scratch) / "baseline"
        baseline.mkdir()
        copy_tree(root, baseline)
        # The copy carries the real data's own failures, if any; each control
        # must add its expected diagnostic to those.
        baseline_errors = set(check(baseline))
        for index, (name, corrupt, expected) in enumerate(CONTROLS):
            target = Path(scratch) / f"control-{index}"
            shutil.copytree(baseline, target)
            corrupt(target)
            errors = set(check(target)) - baseline_errors
            if not any(expected in error for error in errors):
                raise AssertionError(f"negative control {name!r} was not rejected with {expected!r}; got {errors}")
    print(f"acceptance consistency: {len(CONTROLS)} negative controls rejected")


def main():
    # Dune omits hidden directories such as .github from its build tree, so
    # evidence paths resolve against the source root it reports.
    root = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[1])
    errors = check(root)
    if errors:
        print("acceptance consistency failures:", file=sys.stderr)
        for error in errors:
            print("  " + error, file=sys.stderr)
    # The negative controls run whether or not the real data passes.
    run_controls(root)
    if errors:
        return 1
    print("acceptance consistency: inventory and Markdown agree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
