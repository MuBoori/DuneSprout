"""Emit a CycloneDX 1.6 inventory of the three provisioned native prefixes."""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import sys

from provision_native import DEFAULT_DESTINATION, OPENSSL_BUILD, patch_url, sources


# Directory, pkg-config record and shared linker name from provision_native.
LAYOUT = {"openssl": ("openssl", "libcrypto"),
          "postgresql": ("install", "libpq"),
          "phc-winner-argon2": ("argon2", "libargon2")}


def sha256(digest):
    return [{"alg": "SHA-256", "content": digest}]


def identity(source, fixes):
    refs = [{"type": "distribution", "url": source.url, "hashes": sha256(source.sha256)}]
    if source.name == "openssl":
        for fix in fixes["patches"]:
            refs.append({"type": "source-distribution", "url": patch_url(fix),
                         "comment": fix["cve"], "hashes": sha256(fix["sha256"])})
    return {"type": "application" if source.name == "postgresql" else "library",
            "name": source.name, "version": OPENSSL_BUILD if source.name == "openssl" else source.version,
            "externalReferences": refs}


def inventory(source, prefix, library, fixes):
    if prefix.is_symlink() or not prefix.is_dir():
        raise ValueError("missing or indirect native prefix")
    files = []
    aliases = defaultdict(list)
    directory_aliases = []
    pending = [prefix]
    while pending:
        for path in pending.pop().iterdir():
            relative = path.relative_to(prefix).as_posix()
            if path.is_symlink():
                target = path.resolve(strict=True)
                if not target.is_relative_to(prefix):
                    raise ValueError("link leaves native prefix")
                target_name = target.relative_to(prefix).as_posix()
                if target.is_dir():
                    directory_aliases.append((relative, target_name))
                elif target.is_file():
                    aliases[target_name].append(relative)
                else:
                    raise ValueError("unsupported link target")
            elif path.is_dir():
                pending.append(path)
            elif path.is_file():
                with path.open("rb") as stream:
                    digest = hashlib.file_digest(stream, "sha256").hexdigest()
                files.append({"type": "file", "name": relative, "hashes": sha256(digest)})
            else:
                raise ValueError("unsupported native prefix entry")
    suffix = ".dylib" if sys.platform == "darwin" else ".so"
    marker = prefix / "lib/pkgconfig" / (library + ".pc")
    binary = prefix / "lib" / (library + suffix)
    if not binary.is_file() or not marker.is_file() or marker.stat().st_size > 65536:
        raise ValueError("incomplete native installation")
    versions = [line.partition(":")[2].strip() for line in marker.read_text().splitlines()
                if line.startswith("Version:")]
    package = identity(source, fixes)
    if versions != [package["version"]]:
        raise ValueError("installed version disagrees with pin")
    for entry in files:
        links = sorted(aliases.pop(entry["name"], []))
        if links:
            entry["properties"] = [{"name": "framework:symlink", "value": link} for link in links]
    if aliases:
        raise ValueError("unresolved native file alias")
    package["components"] = sorted(files, key=lambda entry: entry["name"])
    if directory_aliases:
        package["properties"] = [
            {"name": "framework:directory-symlink", "value": json.dumps([link, target])}
            for link, target in sorted(directory_aliases)]
    return package


def document(packages):
    return {"bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
            "metadata": {"lifecycles": [{"phase": "post-build"}]}, "components": packages}


def build(root):
    packages = []
    pins, fixes = sources()
    for source in pins:
        directory, library = LAYOUT[source.name]
        packages.append(inventory(source, root / directory, library, fixes))
    return document(packages)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native-root", type=Path, default=DEFAULT_DESTINATION)
    root = parser.parse_args().native_root.resolve(strict=True)
    print(json.dumps(build(root), indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError) as error:
        sys.exit(f"native inventory failed: {type(error).__name__}")
