# Source inventory

See the [license](../LICENSE) and [third-party notices](../THIRD_PARTY_NOTICES.md). This development snapshot excludes historical raw benchmark captures, nested archives, handoff notes and implementation plans.

| Group | Evidence and disposition |
| --- | --- |
| Framework, CLI, bootstrap, examples, tests, docs, build scripts and 43 root opam manifests | Candidate original work subject to contributor review. Verify template output separately and recheck package license metadata before distribution. |
| [Generated applications](application-skeleton.md) | The generator copies the framework license and its scope note into `LICENSES/`. Preview, generation and package installation tests compare both files with the reviewed sources. The [clean Linux check](continuous-integration.md#collect-evidence-for-one-revision) requires both digests from the candidate commit. Review additional dependencies and application-specific terms separately. |
| [PostgreSQL driver](../lib/postgresql_driver/README.md) | Modified Caqti 3.1.0 source. Retain upstream attribution, patch, COPYING, COPYING.LESSER and COPYING.LINKING. The driver records LGPL-3.0-or-later with the LGPL-3.0 linking exception. |
| [PostgreSQL binding overlay](../config/opam-repository/packages/postgresql/postgresql.5.4.0+framework1/opam) | Local patch and package definition. Upstream metadata specifies LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception. Review patch and binary distribution separately. |
| [Schedule tables](../lib/schedule/schedule_zone_data.ml) | Generated from IANA 2026f. Preserve the [tzdata notice](../lib/schedule/tzdata-LICENSE) and review its file exceptions. |
| [Text tests](../test/text/test_text.ml) | Unicode 18 normalization examples. Retain [Unicode License v3](../test/text/UNICODE-LICENSE.txt). |
| [Crypto fixtures](../test/fixtures/crypto/README.md) | Keep vector provenance, hashes and notices. Review OpenSSL, NIST, RFC and other source terms individually. Keep the public RSA rejection certificate only as a negative test fixture. |
| [Dependency snapshot](../dependencies.opam.export), [native provisioning](../scripts/provision_native.py), Go modules and frontend locks | Inventory resolved versions, sources, licenses and notices per artifact before shipping dependencies or compiled binaries. The snapshot alone cannot establish redistribution rights. |
