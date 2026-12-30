"""Synthetic, private certificate material for the owned PG network fixtures."""

def issue(work, ssl, label, cn, issuer=None, purpose=None, algorithm="ML-DSA-65", expired=False, dns="db.test"):
    ssl("genpkey", "-algorithm", algorithm, "-out", label + ".key")
    (work / (label + ".key")).chmod(0o600)
    ca = purpose is None
    exts = ["basicConstraints=critical,CA:" + ("TRUE" if ca else "FALSE"),
            "keyUsage=critical," + ("keyCertSign,cRLSign" if ca else "digitalSignature"),
            "subjectKeyIdentifier=hash"]
    if purpose: exts.append("extendedKeyUsage=" + purpose)
    if purpose == "serverAuth": exts.append("subjectAltName=DNS:" + dns)
    if issuer:
        exts.append("authorityKeyIdentifier=keyid:always")
        ext = work / (label + ".ext")
        ext.write_text("\n".join(exts) + "\n")
        ssl("req", "-new", "-key", label + ".key", "-subj", "/CN=" + cn, "-out", label + ".csr")
        dates = ["-not_before", "20200101000000Z", "-not_after", "20210101000000Z"] if expired else ["-days", "2"]
        ssl("x509", "-req", "-in", label + ".csr", "-CA", issuer + ".pem", "-CAkey", issuer + ".key",
            "-CAcreateserial", "-extfile", str(ext), *dates, "-out", label + ".pem")
    else:
        ssl("req", "-new", "-x509", "-key", label + ".key", "-subj", "/CN=" + cn,
            "-days", "2", *[part for ext in exts for part in ("-addext", ext)], "-out", label + ".pem")
    ssl("x509", "-in", label + ".pem", "-outform", "DER", "-out", label + ".der")
