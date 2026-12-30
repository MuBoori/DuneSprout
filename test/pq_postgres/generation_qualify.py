"""Owned PostgreSQL qualification of operator-provisioned transport generations."""
import argparse
from functools import partial
import os
from pathlib import Path
import tempfile
from generation_controls import admission, offline_pack
from pki_fixture import issue
from qualify import run


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    args = parser.parse_args()
    prefix = args.openssl_prefix.resolve()
    src = Path(__file__).resolve().parent
    native = src.parents[1] / "lib/db_pq/native"
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pq-gen-") as temp:
        work = Path(temp)
        env = {"PATH": os.defpath, "LC_ALL": "C", "HOME": temp, "OPENSSL_CONF": "/dev/null"}
        call = lambda argv: run(argv, env=env, cwd=work)
        ssl = lambda *argv: call([prefix/"bin/openssl", *argv])
        signed = partial(issue, work, ssl)
        signed("server-ca", "server-ca")
        signed("client-ca", "client-ca")
        signed("client", "framework-driver", "client-ca", "clientAuth")
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", "client.key", "-outform", "DER", "-out", "key.pk8")
        helper, packer = work / "helper", work / "packer"
        for source, executable in [("driver_helper.c", helper), ("pack_generation.c", packer)]:
            files = [native/f for f in ("profile.c", "mutual.c", "generation.c", source)]
            call(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-DFWPQ_OPERATOR", "-I"+str(prefix/"include"),
                  *files, prefix/"lib/libssl.a", prefix/"lib/libcrypto.a", "-o", executable])
        read = lambda name: (work/name).read_bytes()
        material = dict(epoch=1, address="127.0.0.1", port=5432, dns="db.test", login="fw_driver",
                        database="postgres", cn="framework-driver", server_ca=read("server-ca.der"),
                        client_ca=read("client-ca.der"), leaf=read("client.der"), key=read("key.pk8"))
        signed("rsa-ca", "classical-test-ca", algorithm="RSA")
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", "rsa-ca.key", "-outform", "DER", "-out", "rsa.pk8")
        for name in ("rsa-ca.der", "rsa.pk8"):
            (work/name).chmod(0o600)
        offline_pack(work, material, packer)
        admission(work, helper, env, material)
        print("Validated complete generation admission and rejection controls.", flush=True)


if __name__ == "__main__":
    main()
