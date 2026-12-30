"""Derive advisory input for the upstream source of the pinned PostgreSQL binding."""

import argparse
from pathlib import Path
import re

REPAIRED = b"postgresql.5.4.0+framework1"
UPSTREAM = b"postgresql.5.4.0"
INSTALLED = re.compile(rb"^installed: \[\n(?P<packages>[^\]]*)^\]$", re.MULTILINE)
BINDING = re.compile(rb'^[ \t]*"(postgresql\.[^"\r\n]+)"[ \t]*$', re.MULTILINE)


def upstream_export(export):
    blocks = list(INSTALLED.finditer(export))
    if len(blocks) != 1:
        raise ValueError("expected one installed package list")
    block = blocks[0]
    identities = list(BINDING.finditer(block["packages"]))
    if [match[1] for match in identities] != [REPAIRED]:
        raise ValueError("expected one installed PostgreSQL binding at the reviewed revision")
    start, end = identities[0].span(1)
    offset = block.start("packages")
    return export[:offset + start] + UPSTREAM + export[offset + end:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("derived", type=Path)
    args = parser.parse_args()
    if args.source.resolve() == args.derived.resolve():
        parser.error("use a separate derived output path")
    try:
        args.derived.write_bytes(upstream_export(args.source.read_bytes()))
    except ValueError as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
