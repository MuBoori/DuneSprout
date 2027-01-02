"""Bind the final demo's selected native images to its provisioned inventory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import native_sbom as sbom

# Same order as the pins returned by provision_native.sources().
IMAGES = {
    "linux": ("libcrypto.so.3", "libpq.so.5", "libargon2.so.1"),
    "darwin": ("libcrypto.3.dylib", "libpq.5.dylib", "libargon2.1.dylib"),
}


class ImageError(ValueError):
    """Only fixed diagnostics, never raw loader output or paths."""


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def encoded(document):
    return (json.dumps(document, indent=2) + "\n").encode()


def recorded_images(data, platform):
    """Check the pinned identities, source hashes and unambiguous file mappings."""
    doc = json.loads(data)
    packages = doc["components"]
    if encoded(sbom.document(packages)) != data:
        raise ValueError("noncanonical native inventory")
    pins, fixes = sbom.sources()
    digests = []
    for source, package, image in zip(pins, packages, IMAGES[platform], strict=True):
        if any(package[k] != value for k, value in sbom.identity(source, fixes).items()):
            raise ValueError("unexpected native component identity")
        files = {}
        for entry in package["components"]:
            digest = entry["hashes"][0]["content"]
            if (entry["type"] != "file" or entry["hashes"] != sbom.sha256(digest)
                    or not re.fullmatch("[0-9a-f]{64}", digest)):
                raise ValueError("invalid native file digest")
            for link in entry.get("properties", []):
                if link["name"] != "framework:symlink":
                    raise ValueError("unexpected file property")
            for name in [entry["name"], *(link["value"] for link in entry.get("properties", []))]:
                if not name or name in files or any(p in ("", ".", "..") for p in name.split("/")):
                    raise ValueError("invalid or duplicate native file")
                files[name] = entry
        lib = sbom.LAYOUT[source.name][1]
        linker = "lib/" + lib + (".so" if platform == "linux" else ".dylib")
        actual = files.get("lib/" + image)
        if (not actual or files.get(linker) is not actual or "lib/pkgconfig/" + lib + ".pc" not in files):
            raise ValueError("missing or inconsistent native linker aliases")
        digests.append(actual["hashes"][0]["content"])
    return digests


def selected(output, platform, expected):
    seen = set()
    for line in output.splitlines():
        if platform == "linux":
            if "not found" in line:
                raise ValueError("unresolved shared library")
            match = re.fullmatch(r"\s*(\S+) => (/.+) \(0x[0-9a-fA-F]+\)\s*", line)
            if not match:
                continue
            name, path = match.groups()
        else:
            match = re.fullmatch(r"dyld\[\d+\]: (?:<[0-9a-fA-F-]+> )?(/.+)", line)
            if not match:
                continue
            path = match[1]
            # Darwin 25 also loads LibreSSL from the dyld shared cache.
            # As in test/crypto_cli_images.py, this exact system image
            # neither conflicts with nor supplies the required OpenSSL 3.
            if path == "/usr/lib/libcrypto.46.dylib":
                continue
            name = Path(path).name
        kind = name.partition(".")[0]
        if kind not in expected:
            continue
        if (kind in seen or not Path(path).samefile(expected[kind])
                or (platform == "linux" and name != expected[kind].name)):
            raise ImageError("unexpected or duplicate native image")
        seen.add(kind)
    if seen != set(expected):
        raise ImageError("incomplete native image selection")


def probe(exe, platform):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("LD_", "DYLD_", "FRAMEWORK_", "PG"))}
    env.update(LC_ALL="C", FRAMEWORK_ENV="test")
    if platform == "darwin":
        env["DYLD_PRINT_LIBRARIES"] = "1"
    result = subprocess.run([exe, "inspect", "--json"], env=env, capture_output=True,
                            check=True, timeout=30)
    doc = json.loads(result.stdout)
    if doc["ok"] is not True or doc["operation"] != "inspect":
        raise ImageError("unexpected demo inspection")
    if platform == "darwin":
        return result.stderr.decode()
    return subprocess.run(["ldd", exe], env=env, capture_output=True,
                          text=True, check=True, timeout=30).stdout


def receipt(platform, profile, demo, data, *, paths=None):
    digests = recorded_images(data, platform)
    if paths is not None and [sha(lib) for lib in paths] != digests:
        raise ImageError("native image digest mismatch")
    return " ".join(["native-images-v1", platform, profile, demo, hashlib.sha256(data).hexdigest(),
                     *digests]) + "\n"


def retain_images(directory, paths):
    # Materialize the selected SONAMEs as independent files for offline review.
    directory.mkdir(mode=0o700)
    copies = []
    for path in paths:
        copy = directory / path.name
        with path.open("rb") as source, copy.open("xb") as target:
            shutil.copyfileobj(source, target, length=64 * 1024)
        copies.append(copy)
    return copies


def verify(exe, data, profile, *, review_images=None):
    platform = sys.platform
    if review_images is not None and (platform, profile) != ("linux", "installed"):
        raise ImageError("review copies require an installed Linux demo")
    root = Path(os.environ["PG_BINDIR"]).resolve(strict=True).parents[1]
    expected = {}
    for variable, (directory, _), image in zip(
            ("FRAMEWORK_OPENSSL_PREFIX", "PG_BINDIR", "FRAMEWORK_ARGON2_PREFIX"),
            sbom.LAYOUT.values(), IMAGES[platform], strict=True):
        prefix = root / directory
        configured = Path(os.environ[variable]).resolve(strict=True)
        if configured != (prefix / "bin" if variable == "PG_BINDIR" else prefix):
            raise ImageError("inconsistent native prefixes")
        expected[image.partition(".")[0]] = prefix / "lib" / image
    if data != encoded(sbom.build(root)):
        raise ImageError("native installation changed after provisioning")
    demo = sha(exe)
    selected(probe(exe, platform), platform, expected)
    if demo != sha(exe):
        raise ImageError("demo changed during inspection")
    result = receipt(platform, profile, demo, data, paths=expected.values())
    if review_images is not None:
        copies = retain_images(review_images, expected.values())
        receipt(platform, profile, demo, data, paths=copies)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", choices=("dev", "release", "installed"))
    parser.add_argument("inventory", type=Path)
    parser.add_argument("--demo", type=Path, default=Path("_build/default/examples/demo/main.exe"))
    parser.add_argument("--review-images", type=Path)
    args = parser.parse_args()
    try:
        sys.stdout.write(verify(args.demo.resolve(strict=True), args.inventory.read_bytes(), args.profile,
                                review_images=args.review_images))
    except ImageError as error:
        sys.exit("Native image verification failed: " + str(error))
    except (OSError, ValueError, TypeError, KeyError, IndexError, RuntimeError,
            subprocess.SubprocessError, RecursionError) as error:
        sys.exit("Native image verification failed: " + type(error).__name__)
