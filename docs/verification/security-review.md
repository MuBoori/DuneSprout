# Security review for the single-server candidate

Use this index to reproduce the checks for a private record, from sign-in
to the worker receipt and sign-out. The references select requirements from
[OWASP ASVS 5.0.0](https://github.com/OWASP/ASVS/tree/v5.0.0/5.0/en).
This is a partial test map. Every row needs an independent assessment.
No ASVS level or production approval has been established.

Start with the [tested revisions](production-preflight.md). For a new
candidate, record the commit, artifact digest, platform, profile and
configuration identifier. Run the [framework checks](../continuous-integration.md)
in both profiles and the additional fixtures below. Keep test accounts and
disposable databases separate from staging and production.

| ASVS 5.0.0 | Local checks to inspect | Questions for the candidate review |
| --- | --- | --- |
| [12.1.3, 12.3.2](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x21-V12-Secure-Communication.md) | [Listener](../../test/http_pq/qualify_dispatch.py) and [controlled client](../../test/http_pq/qualify_controlled.py) check mutual identity before a public read. | Does the deployed ingress reject a revoked peer during rotation? How is its verified identity bound to the application request? The [PQ requirements](../superpowers/specs/2026-12-03-post-quantum-security.md) are additional project policy. |
| [6.3.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x15-V6-Authentication.md) | [Login admission](../../test/test_account_admission.py) checks fixed limits. [Sign-in](../../test/test_account_wire.py) checks that denied attempts consume quota. | Are limits effective across restart and concurrent requests at the agreed load? Can a second account still sign in? |
| [7.2.4, 7.4.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x16-V7-Session-Management.md) | [Session flow](../../test/test_account_wire.py) checks token changes at login and refusal of the previous pair. Logout removes the session and replay is denied. | Can either obsolete pair read or write a private record through the deployed client? Check expiry and reauthentication separately. |
| [3.3.1–3.3.4, 3.5.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x12-V3-Web-Frontend-Security.md) | [Wire denials](../../test/test_account_wire.py) exercise duplicate cookies, CSRF and Origin checks on the development listener. | Verify the production cookie names, host scope, Secure, HttpOnly and SameSite policy on issue, rotation and deletion. Repeat cross-origin denials through ingress. Development cookies cannot establish this result. |
| [2.2.2](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x11-V2-Validation-and-Business-Logic.md), [8.2.3](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x17-V8-Authorization.md) | [Protected form and JSON checks](../../test/structured_json/test_validation_wire.py) compare persisted state and write counts after valid and malformed submissions. | Can an extra field set the owner or revision? Check each accepted representation and compare field visibility across accounts. |
| [1.2.1, 1.2.4](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x10-V1-Encoding-and-Sanitization.md) | [Views](../../test/test_view.ml) exercise text, link and rich text contexts. [Queries](../../test/test_query.ml) check named bindings and positional parameters. | Trace each input through the actual template context and repository. Inspect every privileged escape from the typed interfaces in the [trust inventory](../../config/trusted-modules.md). |
| [8.2.2, 8.3.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x17-V8-Authorization.md), [2.3.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x11-V2-Validation-and-Business-Logic.md) | [Transitions](../../test/service_desk/test_transitions.ml) compare offered actions with execution and check the callback count on denial. [Owner notes](../../test/owner_notes/test_browser.py) exercises two accounts. | Submit a withheld action directly and try the other account's identifier. Verify the response, database state and absence of new jobs together. |
| [15.4.2](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x24-V15-Secure-Coding-and-Architecture.md), [2.3.3](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x11-V2-Validation-and-Business-Logic.md) | [Owner notes](../../test/owner_notes/test_browser.py) races two edits. The [private workflow](restore-drill.md#private-submission-through-sign-out) pairs the winning edit with one recovered receipt and rejects cross-account and signed-out requests. | Can the deployed client repeat these checks through the ingress? Confirm failed writes roll back their jobs and the other account cannot read pending or completed status. |
| [16.2.5](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x25-V16-Security-Logging-and-Error-Handling.md) | [Failure logging](../../test/http_failure_logging/test_wire.py) checks synthetic private markers in responses and listener output. | Follow a synthetic failure across the ingress, application, database, worker and alert destination. Check for leaked request bodies, session material or credentials. |

## Reproduce the additional fixtures

Use the project's pinned switch and provisioned native dependencies.
Set `FRAMEWORK_OPENSSL_PREFIX` and `PG_BINDIR` to the qualified installation.
Run each target separately. Follow the [account browser prerequisites](../accounts.md)
for Chrome or Chromium and the Python client. The check uses disposable profiles.

```sh
export EIO_BACKEND=posix
opam exec --root .opam-root --switch . -- dune build -j 1 --force @test/structured_json/wire
opam exec --root .opam-root --switch . -- dune build -j 1 --force @test/owner_notes/browser
opam exec --root .opam-root --switch . -- dune build -j 1 --force @test/http_pq/qualification
opam exec --root .opam-root --switch . -- dune build -j 1 --force @test/http_pq/typed_dispatch
```

Repeat with `--profile release` and run the [installed restore drill](restore-drill.md)
in both profiles. Record unavailable prerequisites as missing evidence.
Keep production serving disabled throughout local verification.

## Record the decision

For each item retain the test ID, exact revision and digest, reviewer,
date, result, sanitized evidence reference and outstanding findings.
Document the scope of exclusions, including private trust enrollment
versus [12.2.2](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x21-V12-Secure-Communication.md) if the service is externally exposed.
Link fixes to retests on the replacement candidate. Record only a private
tracking reference for sensitive findings. Follow the [release gates](../release-plan.md#release-candidate-and-v10)
before any promotion.
