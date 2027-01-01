import hashlib
import subprocess
import sys
import tempfile


# Frozen before the allocation-only encoder refactor (c65e26ca).
EXPECTED = "a92ec9f79eaa257178a55a94debba1f493fb18546dacde82a52be05a7d415f6b"
HINTS = [-8192, -1, 0, 1, 1024, 2048, 8192, 262144]
BLOCK = 64 * 1024


def compare(reference, actual, hint):
    reference.seek(0)
    while True:
        expected = reference.read(BLOCK)
        if actual.read(BLOCK) != expected:
            raise AssertionError(f"JSON corpus differs for size hint {hint}")
        if not expected:  # Both streams must reach EOF together.
            return


def check(exe):
    # Keep one private reference on disk and stream each candidate once.
    with tempfile.TemporaryFile() as reference:
        subprocess.run([exe, "--corpus"], stdout=reference, check=True)
        reference.seek(0)
        digest = hashlib.sha256()
        rows = 0
        while chunk := reference.read(BLOCK):
            digest.update(chunk)
            rows += chunk.count(b"\n")
        if digest.hexdigest() != EXPECTED:
            raise AssertionError("JSON output/error/projector contract changed")
        for hint in HINTS:
            with subprocess.Popen([exe, "--corpus-hint", str(hint)], stdout=subprocess.PIPE) as child:
                compare(reference, child.stdout, hint)
                if child.wait():
                    raise subprocess.CalledProcessError(child.returncode, child.args)
    print(f"{rows} output/error/projector rows matched for {len(HINTS)} hints")


if __name__ == "__main__":
    check(sys.argv[1])
