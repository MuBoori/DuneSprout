# Changelog

## Unreleased

This development snapshot has no stable API or supported production release.
The package version `0.1.0~dev` identifies work in progress.

### Security

- Require OpenSSL 3.5.10+ds.1 with six upstream fixes. Existing checkouts
  need a [fresh native prefix](docs/dependency-audit.md#upgrade-an-existing-checkout).
  Rebuild private container volumes before running live transport checks.

### Fixed

- Starter locks now resolve with both the system and opam-built OCaml 5.5.2
  compilers. The compiler version and all other dependency pins stay exact.

### Added

- `dsprout context` combines compiled application details with a short API
  reference. `dsprout verify` forces development and release checks in order.
  Existing example and migration pin options select the app verifier.

- [One CLI for generated applications](docs/application-skeleton.md#one-cli-for-project-commands).
  Use `dsprout new`, `dsprout list`, `dsprout test` and the app’s registered
  commands, including `serve`, `migrate` and `make:job`. Existing
  `framework-new` scripts continue to work.
- Typed routes, request validation, rendering and JSON translation catalogs.
- PostgreSQL repositories, migrations and owner-scoped relationships.
- Transactional jobs, worker receipts, chains and batches.
- Offline command discovery and generated application guidance.

### Security and deployment

- The controlled post-quantum HTTP [test matrix](docs/verification/pq-http-preview.md)
  covers expiry of the server certificate path and refusal of incompatible peers.
- Production HTTP serving remains disabled. See [security status](docs/security-status.md)
  and the [release plan](docs/release-plan.md) for outstanding work.
