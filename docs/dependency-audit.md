# Dependency checks

Publication is on hold. The OpenSSL 3.5.10 pin has six advisory findings. Recheck the [upstream advisory](https://openssl-library.org/news/secadv/20261229.txt) and requalify a verified patched release before publication.

The Darwin snapshot uses asn1-combinators 0.4.1 and x509 1.3.0. Check both the recorded switch and its upstream PostgreSQL binding identity with opam-audit. Audit the example frontend lock with npm audit and both HTTP benchmark modules with govulncheck. Review [third-party notices](../THIRD_PARTY_NOTICES.md) before distribution.
