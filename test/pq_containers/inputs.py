"""Authorized native build inputs: pins, host-side verification and the inputs volume.

Nothing here downloads anything. The operator fetches the authorized archives
separately (spec Amendment 1) into a private directory outside the checkout.
`populate` checks every file against its pinned SHA-256 before anything reaches
the engine, streams the verified files as a tar archive into a new, labelled
`fw-pq-inputs-<digest>` volume through `docker cp` (no bind mount), and then
re-checks the hashes inside an offline, read-only container.

`missing-opam` is an offline listing of the `dependencies.opam.export` source
archives that `.opam-root/download-cache` does not hold, with their recorded
checksums. It reads two local paths and contacts nothing.

Usage:
  python3 -B -I inputs.py verify SOURCE_DIR
  python3 -B -I inputs.py populate SOURCE_DIR [--context NAME] [--image ID]
  python3 -B -I inputs.py missing-opam [--export PATH] [--cache PATH] [--json]
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import sys
import tarfile
import urllib.parse

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import engine as engine_module  # noqa: E402

# Spec "Prerequisites requiring user go-ahead", items 1, 2, 3 and 5. The native build
# names and hashes are the list in build_private_linux_native.sh, byte for byte.
PINS = (
    ("postgresql-19.0.tar.bz2", "a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d"),
    ("openssl-3.5.10.tar.gz", "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"),
    ("debian/bison_2%3a3.8.2+dfsg-1+b2_arm64.deb", "36b26ef0700504923089b4920e0bd704ff03de750515c90399cbc69bf43aed6d"),
    ("debian/flex_2.6.4-8.2+b4_arm64.deb", "2b5f5aa509bc12ef82cc42b854704ff538efabea9824b49ed53418f1eba43d51"),
    ("debian/m4_1.4.19-8_arm64.deb", "6f1cd89c9f42844682e2aa8529511f53ad44d4ecb0f1df459a7302be0e1d4f85"),
    ("7b8b76968ed09e0d9b9e4a920f269c4b639953f9.patch", "2c2a48ed62307c0bddde95ee08f51b8becbd80cf54f42a602cc11a90a202bc7c"),
    ("efa1372d949a1ceb61063aa4cd9fb89caeca1257.patch", "507437f7344d6bcf6b4255c9e8d16f4799b0e75f205561f2881d042990d016ae"),
    ("1de0360563458bbcef1f0411bef00824f04601e1.patch", "2e334e3f4d2ec7c7d96ada0a9540a41048409e9c24db55db6975313dd8ad64e9"),
    ("9174ab1d126ac2b10b38c9ca825fa7330f4250f1.patch", "a5a735bae0b31036c0913b0375b7724695c62a234bd9ab762d8a6bac9e372e28"),
    ("f89bf3e87a0927178b054f1de40df9b84c83b2f2.patch", "ce39035f8708c740eccff97f7798ecb285037f14cc890ed719d4977a96841da1"),
    ("03ac1828829ae7f5cc5a382cf91856ec474dd3b0.patch", "67fbbfa565cb4f00162f4892b61312c65af168c62efbf8cf4dbe3c5304c057a9"),
    ("postgresql-15.20.tar.bz2", "30e65cbbb771a39b553ed2df7e65622e65647aed55dbc19bd0fe853ff0a08442"),
)
MANIFEST = "inputs.sha256"
VOLUME_PREFIX = "fw-pq-inputs-"
ARTIFACT_KEY = engine_module.LABEL_KEY + ".artifact"
MANIFEST_KEY = engine_module.LABEL_KEY + ".manifest"
_SHA256 = re.compile(r"[0-9a-f]{64}")
_CHUNK = 1 << 20


class InputError(Exception):
    """A closed input failure: missing:<name>, digest_mismatch:<name>, not_regular:<name> and so on."""

    def __init__(self, reason, detail=""):
        super().__init__(reason)
        self.reason = reason
        self.detail = detail


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(_CHUNK), b""):
            digest.update(block)
    return digest.hexdigest()


def candidates(name):
    """Local file names accepted for a pinned name: as pinned, URL-decoded, or without a Debian epoch."""
    base = name.rsplit("/", 1)[-1]
    decoded = urllib.parse.unquote(base)
    return list(dict.fromkeys([base, decoded, re.sub(r"_\d+:", "_", decoded, count=1)]))


def manifest_text(pins=PINS):
    """The sha256sum-format manifest stored in the volume, in pin order."""
    return "".join(f"{digest}  {name}\n" for name, digest in pins)


def manifest_digest(pins=PINS):
    return hashlib.sha256(manifest_text(pins).encode()).hexdigest()


def volume_name(pins=PINS):
    return VOLUME_PREFIX + manifest_digest(pins)[:16]


def verify(source_dir, pins=PINS):
    """Map each pinned name to a verified regular file in `source_dir`, or raise InputError.

    A link, a missing file, two candidate files for one pin, or any hash other than
    the pinned one is refused before the engine is contacted.
    """
    source = Path(source_dir)
    if not source.is_dir() or source.is_symlink():
        raise InputError("source_not_directory", str(source))
    found = {}
    for name, digest in pins:
        if not _SHA256.fullmatch(digest):
            raise InputError(f"bad_pin:{name}")
        present = [source / item for item in candidates(name) if os.path.lexists(source / item)]
        if not present:
            raise InputError(f"missing:{name}", f"none of {candidates(name)} in the source directory")
        if len(present) > 1:
            raise InputError(f"ambiguous:{name}", ", ".join(path.name for path in present))
        path = present[0]
        if not stat.S_ISREG(os.lstat(path).st_mode):
            raise InputError(f"not_regular:{name}", f"{path.name} is not a regular file")
        observed = sha256_file(path)
        if observed != digest:
            raise InputError(f"digest_mismatch:{name}", f"{path.name}: {observed} != {digest}")
        found[name] = path
    return found


def tar_stream(files, pins=PINS):
    """A tar archive (bytes) of the verified files plus the manifest; root-owned, read-only, mtime 0."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
        directories = sorted({str(Path(name).parent) for name, _ in pins} - {"."})
        for directory in directories:
            info = tarfile.TarInfo(directory)
            info.type, info.mode = tarfile.DIRTYPE, 0o755
            archive.addfile(info)
        entries = [(name, files[name].read_bytes()) for name, _ in pins]
        entries.append((MANIFEST, manifest_text(pins).encode()))
        for name, data in entries:
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), 0o444
            archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


def volume_exists(engine, name):
    return engine.run("volume", "inspect", name, check=False).returncode == 0


def remove_owned_volume(engine, name, kind):
    """Remove `name` only if it carries this module's artifact label for `kind`."""
    found = engine.run("volume", "inspect", name, check=False)
    if found.returncode:
        return False
    labels = json.loads(found.stdout)[0].get("Labels") or {}
    if labels.get(ARTIFACT_KEY) != kind:
        raise InputError("foreign_volume", f"{name} is not a {kind} artifact volume")
    engine.run("volume", "rm", name, timeout=90)
    return True


def copy_into_volume(engine, image_id, volume, destination, data, key, token):
    """Stream a tar archive into `volume` through a created, never-started, offline container."""
    created = engine.output("container", "create", "--pull=never", "--network", "none",
                            "--label", f"{key}={token}", "--security-opt", "no-new-privileges",
                            "--mount", f"type=volume,src={volume},dst={destination}",
                            "--entrypoint", "/bin/true", image_id).strip()
    try:
        engine.run("cp", "-", f"{created}:{destination}", data=data, binary=True, timeout=300)
    finally:
        engine.run("container", "rm", "--force", created, check=False, timeout=90)


def check_in_container(engine, image_id, volume, key, token):
    """`sha256sum -c` of the manifest inside an offline, read-only container. Returns its output."""
    result = engine.run("run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                        "--label", f"{key}={token}", "--security-opt", "no-new-privileges",
                        "--mount", f"type=volume,src={volume},dst=/inputs,readonly",
                        "--workdir", "/inputs", "--entrypoint", "sha256sum",
                        image_id, "-c", MANIFEST, check=False, timeout=300)
    return result.returncode, result.stdout + result.stderr


def populate(engine, source_dir, image_id, pins=PINS, out=sys.stdout):
    """Verify, then create and fill the inputs volume. Returns its record for artifacts.json."""
    files = verify(source_dir, pins)
    engine.image(image_id)
    name = volume_name(pins)
    if volume_exists(engine, name):
        raise InputError("volume_exists", f"{name} already exists; remove it by label to rebuild")
    key, token = engine_module.new_label()
    engine.run("volume", "create", "--label", f"{ARTIFACT_KEY}=inputs",
               "--label", f"{MANIFEST_KEY}={manifest_digest(pins)}", name)
    try:
        copy_into_volume(engine, image_id, name, "/inputs", tar_stream(files, pins), key, token)
        status, output = check_in_container(engine, image_id, name, key, token)
        print(output.rstrip(), file=out)
        if status:
            raise InputError("volume_check_failed", f"sha256sum -c exited {status}")
    except BaseException:
        remove_owned_volume(engine, name, "inputs")
        raise
    finally:
        engine.cleanup(key, token)
    return {"volume": name, "manifest": MANIFEST, "sha256": manifest_digest(pins),
            "files": {pin: digest for pin, digest in pins}}


# --- offline opam listing -------------------------------------------------------

_PACKAGE = re.compile(r'^package "(?P<name>[^"]+)" \{$')
_VERSION = re.compile(r'^  version: "(?P<version>[^"]+)"$')
_SOURCE_START = re.compile(r'^  (?:url|extra-source "(?P<file>[^"]+)") \{$')
_QUOTED = re.compile(r'"([^"]*)"')


def opam_sources(text):
    """[(package.version, kind, src, [checksums])] for each url and extra-source in an opam export."""
    sources, package, version, block = [], None, None, None
    for line in text.splitlines():
        found = _PACKAGE.match(line)
        if found:
            package, version = found["name"], None
            continue
        found = _VERSION.match(line)
        if found and package:
            version = found["version"]
            continue
        found = _SOURCE_START.match(line)
        if found and package:
            block = {"kind": "url" if found["file"] is None else f"extra-source {found['file']}", "lines": []}
            continue
        if block is not None:
            if line == "  }":
                body = "\n".join(block["lines"])
                src = re.search(r'src:\s*"([^"]+)"', body)
                checksums = _QUOTED.findall(body.split("checksum:", 1)[1]) if "checksum:" in body else []
                sources.append((f"{package}.{version}", block["kind"], src[1] if src else "", checksums))
                block = None
            else:
                block["lines"].append(line)
    return sources


def installed_packages(text):
    match = re.search(r"^installed: \[\n(?P<body>.*?)^\]", text, re.MULTILINE | re.DOTALL)
    return _QUOTED.findall(match["body"]) if match else []


def cached(checksums, cache):
    """The cache file holding one of `checksums` whose content has that checksum, or None."""
    for item in checksums:
        algorithm, _, value = item.partition("=")
        if algorithm in ("md5", "sha256", "sha512") and re.fullmatch(r"[0-9a-f]+", value):
            path = Path(cache) / algorithm / value[:2] / value
            if path.is_file() and not path.is_symlink():
                digest = hashlib.new(algorithm)
                with open(path, "rb") as handle:
                    for block in iter(lambda: handle.read(_CHUNK), b""):
                        digest.update(block)
                if digest.hexdigest() == value:
                    return path
    return None


def missing_opam(export, cache):
    """The export's source archives absent from the download cache, and a summary."""
    text = Path(export).read_text()
    sources = opam_sources(text)
    missing, files = [], set()
    for package, kind, src, checksums in sources:
        path = cached(checksums, cache)
        if path is None:
            missing.append({"package": package, "kind": kind, "src": src, "checksums": checksums})
        else:
            files.add(path)
    with_source = {package for package, *_ in sources}
    installed = installed_packages(text)
    summary = {"installed": len(installed), "with_source": len(with_source),
               "without_source": sorted(set(installed) - with_source),
               "sources": len(sources), "cached": len(sources) - len(missing), "cache_files": len(files),
               "missing": len(missing)}
    return missing, summary


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    verify_cmd = commands.add_parser("verify")
    verify_cmd.add_argument("source", type=Path)
    populate_cmd = commands.add_parser("populate")
    populate_cmd.add_argument("source", type=Path)
    populate_cmd.add_argument("--context")
    populate_cmd.add_argument("--image")
    listing = commands.add_parser("missing-opam")
    root = HERE.parents[1]
    listing.add_argument("--export", type=Path, default=root / "dependencies.opam.export")
    listing.add_argument("--cache", type=Path, default=root / ".opam-root" / "download-cache")
    listing.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    try:
        if args.command == "verify":
            files = verify(args.source)
            for name, digest in PINS:
                print(f"{digest}  {name}  <- {files[name].name}")
            print(f"PASS inputs verified {len(PINS)}/{len(PINS)} manifest={manifest_digest()} volume={volume_name()}")
            return 0
        if args.command == "populate":
            pins = json.loads((HERE / "artifacts.json").read_text())
            image = args.image or pins["build_image"]["id"]
            engine = engine_module.connect(args.context)
            record = populate(engine, args.source, image)
            print(json.dumps(record, indent=2))
            print(f"PASS inputs volume {record['volume']} sha256={record['sha256']}"
                  + "".join(f" residual={r}" for r in engine.residuals))
            return 0
        missing, summary = missing_opam(args.export, args.cache)
        if args.json:
            print(json.dumps({"schema_version": 1, "summary": summary, "missing": missing}, indent=2))
        else:
            for item in missing:
                print(f"{item['package']}\t{item['kind']}\t{item['src']}\t{' '.join(item['checksums'])}")
            print(f"missing {summary['missing']} of {summary['sources']} source archives "
                  f"({summary['cached']} cached in {summary['cache_files']} files whose content matches; "
                  f"{summary['installed']} installed packages, "
                  f"{len(summary['without_source'])} without a source)")
        return 0
    except InputError as error:
        if error.detail:
            print(f"refused: {error.detail}", file=sys.stderr)
        print(f"FAILED inputs: {error.reason}")
        return 1
    except (engine_module.Skip, engine_module.Refused) as error:
        print(f"FAILED inputs: engine {error.reason}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
