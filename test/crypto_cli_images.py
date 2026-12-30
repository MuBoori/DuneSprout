"""Read the crypto library paths reported by the platform's loader."""
from pathlib import Path
import re


def openssl_images(trace, platform):
    if platform == "darwin":
        loaded = re.compile(r"^dyld\[\d+\]: (?:<[^>]+> )?(/.*)$")
    elif platform.startswith("linux"):
        loaded = re.compile(r"^\s*\d+:\s+calling init: (/.+)$")
    else:
        raise ValueError("Unsupported platform for OpenSSL CLI loader verification")

    images = set()
    for line in trace.splitlines():
        match = loaded.fullmatch(line.strip())
        if not match:
            continue
        # Darwin 25 loads this LibreSSL image through libSystem from dyld's
        # shared cache. It is separate from the two required OpenSSL 3 images.
        if platform == "darwin" and match.group(1) == "/usr/lib/libcrypto.46.dylib":
            continue
        image = Path(match.group(1))
        if image.name.startswith(("libcrypto.", "libssl.")):
            images.add(image.resolve(strict=True))
    return images
