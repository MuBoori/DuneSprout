import hashlib, subprocess, sys
exe = sys.argv[1]
base = subprocess.check_output([exe, "--corpus"])
# Frozen before the allocation-only encoder refactor (c65e26ca).
assert hashlib.sha256(base).hexdigest() == "a92ec9f79eaa257178a55a94debba1f493fb18546dacde82a52be05a7d415f6b", "JSON output/error/projector contract changed"
hints = [-8192, -1, 0, 1, 1024, 2048, 8192, 262144]
for hint in hints:
    actual = subprocess.check_output([exe, "--corpus-hint", str(hint)])
    assert actual == base, hint
print(f"{len(base.splitlines())} output/error/projector rows matched for {len(hints)} hints")
