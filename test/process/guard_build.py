"""Builds what test_guard.py and test_run.py need.

    guard_build.py fixture|unkillable|late|unwatched|drowsy|sleepy|halting|resting|
                   unadopted|unlisted|few SOURCE OUTPUT -- CC...

The variants are the guard's source with system calls replaced (guard_variants.h).
"few" has one number replaced instead: it looks at 20 children, not 4096.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

FLAGS = ["-std=c11", "-Wall", "-Wextra", "-Werror"]
VARIANTS = {"fixture": [], "guard": [], "few": [],
            "unkillable": ["-DFW_GUARD_UNKILLABLE", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "drowsy": ["-DFW_GUARD_DROWSY", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "sleepy": ["-DFW_GUARD_SLEEPY", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "halting": ["-DFW_GUARD_HALTING", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "resting": ["-DFW_GUARD_RESTING", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "unadopted": ["-DFW_GUARD_UNADOPTED", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "unlisted": ["-DFW_GUARD_UNLISTED", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "unwatched": ["-DFW_GUARD_UNWATCHED", "-include", str(Path(__file__).with_name("guard_variants.h"))],
            "late": ["-DFW_GUARD_LATE", "-include", str(Path(__file__).with_name("guard_variants.h"))]}


def build(variant, source, output, compiler, extra=()):
    with tempfile.TemporaryDirectory() as directory:
        if variant == "few":
            text, shipped = Path(source).read_text(), "look_limit = 4096"
            assert text.count(shipped) == 1, ("not once in the source", shipped)
            source = Path(directory) / "guard.c"
            source.write_text(text.replace(shipped, "look_limit = 20"))
        subprocess.run([*compiler, *FLAGS, *extra, *VARIANTS[variant], str(source), "-o", str(output)], check=True, timeout=120)


if __name__ == "__main__":
    assert sys.argv[4] == "--", __doc__
    build(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[5:])
