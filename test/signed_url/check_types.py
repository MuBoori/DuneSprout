"""Check the signed route interface using the pinned compiler and real CMIs."""
from pathlib import Path
import subprocess
import sys
import tempfile


base = """module S = Framework_signed_url
module C = Framework_crypto
module H = Framework_http.Http
module Read = C.Purpose (struct let name = "notes.read" end) ()
module Reset = C.Purpose (struct let name = "notes.reset" end) ()
"""
cases = [
    ("""let check (issuer : Read.t S.issuer) (route : (Read.t,unit) S.endpoint) =
  S.issue issuer route ~expires_in:30 ()
""", None),
    ("""let check (issuer : Read.t S.issuer) (route : (Reset.t,unit) S.endpoint) =
  S.issue issuer route ~expires_in:30 ()
""", "Reset.t"),
    ("""let check (verifier : Reset.t S.verifier) (route : (Read.t,unit) S.endpoint) =
  S.route verifier route (fun () -> H.text "invalid")
""", "Read.t"),
    ("""let check issuer (route : (Read.t,H.Numeric_id.t) S.endpoint) =
  S.issue issuer route ~expires_in:30 "7"
""", "Numeric_id.t"),
    ("let fake : Read.t S.issuer = ()\n", "issuer"),
    ("""let check (issuer : Read.t S.issuer) (route : (Read.t,unit) S.once_endpoint) =
  S.issue_once issuer route ~expires_in:30 ()
""", None),
    ("""let check (verifier : Read.t S.verifier) (route : (Read.t,unit) S.once_endpoint) =
  S.route verifier route (fun () -> H.text "reusable")
""", "once_endpoint"),
    ("""let check (issuer : Read.t S.issuer) (route : (Read.t,unit) S.once_endpoint) =
  S.issue issuer route ~expires_in:30 ()
""", "once_endpoint"),
    ("""let check (issuer : Read.t S.issuer) (route : (Reset.t,unit) S.once_endpoint) =
  S.issue_once issuer route ~expires_in:30 ()
""", "Reset.t"),
    ("let check = S.claim_digest\n", "claim_digest"),
    ("let check = S.route_once_with\n", "route_once_with"),
    ("let check = S.Testing.issue_once_with_jti\n", "Testing"),
]
compiler, *interfaces = sys.argv[1:]
includes = []
for interface in interfaces:
    includes.extend(["-I", str(Path(interface).resolve().parent)])
with tempfile.TemporaryDirectory(prefix="fw-signed-compile-") as directory:
    source = Path(directory) / "admission.ml"
    for fragment, error in cases:
        source.write_text(base + fragment)
        result = subprocess.run([compiler, "-w", "+8+74", "-warn-error", "+8+74",
                                 *includes, "-c", "admission.ml"],
                                cwd=directory, capture_output=True, text=True, timeout=10)
        if error is None:
            assert result.returncode == 0, result.stderr
        else:
            assert result.returncode != 0 and error in result.stderr, result.stderr
print("Compile-time signed endpoint, purpose and issuer checks passed.")
