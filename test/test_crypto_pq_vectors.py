"""Build the test-only ACVP harness against the same qualified library as the wrapper."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source = Path(sys.argv[1]).resolve()
fingerprint = Path(sys.argv[2])
lib = Path(fingerprint.read_text().strip())
argon_lib = Path(fingerprint.with_name("argon2_artifact.path").read_text().strip())
flags = ["-fsanitize=address,undefined", "-fno-omit-frame-pointer"] if "--sanitize" in sys.argv[3:] else []
vectors = Path(__file__).parent / "fixtures" / "crypto"
kem = json.loads((vectors / "mlkem768.json").read_text())
dsa = json.loads((vectors / "mldsa65.json").read_text())
argon2 = json.loads((vectors / "argon2id.json").read_text())

with tempfile.TemporaryDirectory(prefix="framework-pq-kat-") as directory:
    exe = Path(directory) / "kat"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror", *flags,
                    "-I", lib.parent.parent / "include", source, lib, f"-Wl,-rpath,{lib.parent}", "-o", exe], check=True)

    def run(case, record, *names):
        data = bytearray()
        for name in names:
            field = bytes.fromhex(record[name + "_hex"])
            data.extend(len(field).to_bytes(2, "big"))
            data.extend(field)
        subprocess.run([exe, case], input=data, check=True, timeout=15)

    for name, suite in [("kem", kem), ("dsa", dsa)]:
        run(name + "-keygen", suite["key_generation"], "seed", "public_key", "expanded_private_key")
    run("encap", kem["encapsulation"], "public_key", "entropy", "ciphertext", "shared_secret")
    for case in kem["decapsulation"]["cases"]:
        run("decap", kem["decapsulation"] | case, "expanded_private_key", "ciphertext", "shared_secret")
    run("sign", dsa["signing"], "expanded_private_key", "message", "context", "entropy", "signature")
    for case in dsa["verification"]:
        run("verify-valid" if case["valid"] else "verify-invalid", case, "public_key", "message", "context", "signature")

    # Compile the same native key helpers as the wrapper, without retaining OCaml
    # entry points in this standalone executable. This also supports ASan/UBSan.
    headers = subprocess.check_output(["ocamlc", "-where"], text=True).strip()
    strip_unused = "-Wl,-dead_strip" if sys.platform == "darwin" else "-Wl,--gc-sections"
    support = source.parent.parent / "lib" / "crypto" / "native_support.c"
    handles = Path(directory) / "handles"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-O1", "-ffunction-sections", "-fdata-sections", strip_unused, *flags,
                    "-I", headers, "-I", lib.parent.parent / "include",
                    source.with_name("test_crypto_pq_handles.c"), support, lib,
                    "-pthread", "-ldl", f"-Wl,-rpath,{lib.parent}", "-o", handles], check=True)
    subprocess.run([handles], check=True, timeout=15)
    password = Path(directory) / "password"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-O1", "-ffunction-sections", "-fdata-sections", strip_unused, *flags,
                    "-DFRAMEWORK_PASSWORD_STANDALONE", "-I", headers,
                    "-I", lib.parent.parent / "include", "-I", argon_lib.parent.parent / "include",
                    source.with_name("test_crypto_password_native.c"), support, lib, argon_lib,
                    "-pthread", "-ldl", f"-Wl,-rpath,{lib.parent}", f"-Wl,-rpath,{argon_lib.parent}",
                    "-o", password], check=True)

    for name, fixture, fields in [
        ("rfc", argon2["rfc9106"], ("password", "salt", "secret", "ad", "tag")),
        ("fixed", argon2["fixed_profile"], ("password", "salt", "tag")),
        ("candidate", argon2["candidate_profile"], ("password", "salt", "tag")),
    ]:
        data = b"".join(bytes.fromhex(fixture[field + "_hex"]) for field in fields)
        subprocess.run([password, name], input=data, check=True, timeout=15)
    subprocess.run([password, "failure"], check=True, timeout=15)
    encryption = Path(directory) / "encryption"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-O1", "-ffunction-sections", "-fdata-sections", strip_unused, *flags,
                    "-I", headers, "-I", lib.parent.parent / "include",
                    source.with_name("test_crypto_encryption_native.c"), support, lib,
                    "-pthread", "-ldl", f"-Wl,-rpath,{lib.parent}", "-o", encryption], check=True)
    hkdf = json.loads((vectors / "hkdf.json").read_text())
    aes = json.loads((vectors / "aes256gcm.json").read_text())
    cases = [("hkdf", hkdf, ["ikm", "salt", "info", "okm"])]
    for case in aes["cases"]:
        fields = ["key", "iv", "aad", "ciphertext", "tag"]
        cases.append(("valid" if case["valid"] else "invalid", case,
                      fields + (["plaintext"] if case["valid"] else [])))
    cases.append(("envelope", json.loads((vectors / "envelope-v1.json").read_text()),
                  ["master_key", "hkdf_info", "aad", "envelope", "plaintext"]))
    for mode, case, fields in cases:
        data = b"".join(bytes.fromhex(case[name + "_hex"]) for name in fields)
        subprocess.run([encryption, mode], input=data, check=True, timeout=15)
print("Passed RFC 5869 HKDF, NIST AES-256-GCM, envelope operation, provider failure and cleanup checks.")
print("Passed 8 ACVP provider known-answer cases.")
