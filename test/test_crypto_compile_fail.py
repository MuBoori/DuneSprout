import pathlib
import subprocess
import sys
import tempfile

includes = []
for value in sys.argv[1:]:
    artifact = pathlib.Path(value).resolve()
    if not artifact.is_file():
        raise SystemExit(f"Missing interface: {artifact}")
    includes += ["-I", str(artifact.parent)]

fixtures = [
    ("mixed_purpose", """
open Framework_crypto
module Session = Purpose (struct let name = "session" end) ()
module Reset = Purpose (struct let name = "reset" end) ()
let bad runtime (token : Session.t Token.t) (digest : Reset.t Token.digest) =
  Token.matches runtime token digest
""", "Type Reset.t is not compatible with type Session.t"),
    ("raw_provisioning", "let bad = Framework_crypto.Token.token_to_wire", "Unbound value"),
    ("no_public_admission", "module A = Framework_crypto.Admission", "Unbound module"),
    ("no_persistence_admission", "module A = Framework_crypto_persistence.Admission", "Unbound module"),
    ("no_raw_reservation", "let bad = Framework_crypto_bootstrap.Admission.reserve", "Unbound value"),
    ("no_forged_admission", "let bad : Framework_crypto_bootstrap.Admission.t = ()", "Admission.t"),
    ("no_native", "module N = Framework_crypto.Native", "Unbound module"),
    ("no_worker", "module W = Framework_crypto.Worker", "Unbound module"),
    ("no_rsa", "module H = Framework_crypto.Rsa", "Unbound module"),
    ("no_password_record_export", "let bad = Framework_crypto.Password.record_to_string", "Unbound value"),
    ("no_password_record_import", "let bad = Framework_crypto.Password.record_of_string", "Unbound value"),
    ("no_public_password_candidate", "module P = Framework_crypto.Password.Candidate", "Unbound module"),
    ("no_persistence_password_candidate", "module P = Framework_crypto_persistence.Password.Candidate", "Unbound module"),
    ("no_password_input_cast", 'let bad : Framework_crypto.Password.input = "password"', "Password.input"),
    ("no_password_record_cast", 'let bad : Framework_crypto.Password.record = "record"', "Password.record"),
    ("no_runtime_from_persistence", "let bad = Framework_crypto_persistence.with_runtime", "Unbound value"),
    ("no_seed_from_persistence", "module P = Framework_crypto_persistence.Provisioning", "Unbound module"),
]
purpose = """
open Framework_crypto
module Session = Purpose (struct let name = "session" end) ()
module Reset = Purpose (struct let name = "reset" end) ()
"""
fixtures += [
    ("mixed_ring", purpose + "let bad (a : Session.t Encryption.key) (b : Reset.t Encryption.key) = Encryption.keyring ~current:a ~previous:[b]", "Type Reset.t is not compatible with type Session.t"),
    ("mixed_envelope", purpose + 'let bad rt (r : Session.t Encryption.keyring) (e : Reset.t Encryption.envelope) = Encryption.open_ rt r ~context:"" e', "Type Reset.t is not compatible with type Session.t"),
    ("no_master_export", purpose + "let bad = Encryption.encryption_key_to_master", "Unbound value"),
    ("no_master_import", purpose + "let bad = Encryption.encryption_key_of_master", "Unbound value"),
    ("wrong_key_family", purpose + "let bad rt (k : Kem.private_key) = Signing.sign rt Session.value k", "Signing.private_key"),
    ("wrong_key_role", purpose + "let bad rt (k : Kem.public_key) = Kem.decapsulate rt k", "Kem.private_key"),
    ("wrong_sig_role", purpose + "let bad rt (k : Session.t Signing.public_key) = Signing.sign rt Session.value k", "Signing.private_key"),
    ("wrong_sig_key_purpose", purpose + "let bad rt (k : Reset.t Signing.private_key) = Signing.sign rt Session.value k", "Type Reset.t is not compatible with type Session.t"),
    ("wrong_sig_purpose", purpose + "let bad rt k (s : Reset.t Signing.signature) = Signing.verify rt Session.value k ~message:\"m\" s", "Type Reset.t is not compatible with type Session.t"),
    ("shared_not_token", purpose + "let bad rt (s : Kem.shared_secret) = Token.digest rt s", "Token.t"),
    ("no_seed_export", purpose + "let bad = Kem.private_key_to_seed", "Unbound value"),
    ("no_shared_export", purpose + "let bad = Kem.shared_secret_to_bytes", "Unbound value"),
]
for name, source, expected in fixtures:
    with tempfile.TemporaryDirectory(prefix="framework-crypto-types-") as directory:
        path = pathlib.Path(directory) / f"{name}.ml"
        path.write_text(source)
        result = subprocess.run(
            ["ocamlfind", "ocamlc", "-package", "eio", *includes, "-c", str(path)],
            cwd=directory, capture_output=True, text=True,
        )
        if result.returncode == 0 or expected not in result.stderr.partition("Error:")[2]:
            raise SystemExit(f"Expected crypto API compilation rejection for {name}: {result.stderr}")
print(f"Verified {len(fixtures)} crypto API compilation rejections.")
