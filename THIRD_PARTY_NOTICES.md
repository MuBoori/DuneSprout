# Licensing and third-party notices

Original framework code, documentation and framework-authored starter
templates are licensed under the [Apache License, Version 2.0](LICENSE).
The license covers framework material copied into a generated project.
Keep a copy of the license with distributions of that material, retain
applicable notices and mark modified files. Choose terms separately for
your own application code. Generated output may also reference dependencies
with their own terms. Check the actual output before redistribution.

Unless explicitly stated otherwise, contributions intentionally submitted
for inclusion in the Apache-licensed work are governed by section 5 of the
license. Identify any separately licensed material in your pull request.

## Retained upstream terms

| Material | Source and terms |
| --- | --- |
| Modified PostgreSQL driver | [Caqti 3.1.0 provenance and changes](lib/postgresql_driver/README.md), copyright Petter A. Urkedal and contributors. LGPL-3.0-or-later WITH LGPL-3.0-linking-exception. Preserve [GPL](lib/postgresql_driver/COPYING), [LGPL](lib/postgresql_driver/COPYING.LESSER) and the [linking exception](lib/postgresql_driver/COPYING.LINKING). |
| PostgreSQL OCaml binding overlay | [Pinned package and local patch](config/opam-repository/packages/postgresql/postgresql.5.4.0+framework1/opam). The binding declares LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception. |
| Schedule data | Generated from IANA tzdata 2026f. See the [upstream notice and exceptions](lib/schedule/tzdata-LICENSE). |
| Unicode normalization examples | Copyright © 1991-2026 Unicode, Inc. [Unicode License v3](test/text/UNICODE-LICENSE.txt). |
| Cryptographic test data | [Source records, individual credits, notices and hashes](test/fixtures/crypto/README.md) include OpenSSL, NIST and RFC examples. |

Separate terms continue to govern third-party material, including copies
inside test or benchmark archives. The [publication inventory](docs/publication-inventory.md)
tracks outstanding review. This list does not certify a binary distribution.
Review the actual native libraries, OCaml packages, frontend dependencies
and generated files included in each release.
