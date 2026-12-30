# Operator grants

**Status:** the grant format, its verifier, the offline issuer and audit
store v2 exist. In production, `audit:install --force` requires a bootstrap
grant and `audit:upgrade --force` a migration grant, each consumed once with
its audit entry (see [audit.md](audit.md#audit-store-v2)). In `framework-demo`,
generated starters and `framework-scheduler`, every production database
command (reads, `--pretend` previews, writes and migrations) requires
`--grant FILE` ([below](#the-demo-production-gate),
[generated applications and the scheduler](#generated-applications-and-the-scheduler)).
`agent-dev-03` is **partial**: every row of the design's acceptance mapping
passes in development and release builds, and operator key rotation, grant
revocation and the other gaps in [Limits](#limits) and the
[verification record](verification/agent-dev-03-2026-12-09.md) remain.
This is not a Laravel parity or production-readiness claim.

Design: [agent-dev-03 capability grants](superpowers/specs/2026-12-07-agent-dev-03-capability-grants-design.md)
and its Amendment 1.

## What exists

| Part | Package | Role |
| --- | --- | --- |
| `Framework_grant` | `framework-audit.grant` | Encodes, decodes and verifies `framework.grant.v1` grants. Pure apart from the crypto runtime, with no database dependency, so verification cannot run inside a database checkout. Ordinary code may name it once its root is approved. |
| `Framework_grant_issuer` | `framework-grant.issuer` | Operator seed custody, `grant:key-init` and `grant:issue`. Restricted (`restricted-module`), and not linked by the demo, `framework-scheduler` or generated starters (`test/grant/test_policy.py`, `test/application_skeleton/test_generator.py`). |
| `framework-grant` | `framework-grant` | The offline executable for both commands. It opens no database connection and no listener. |

## The grant

A grant is a text file of canonical `name=value` lines in fixed order, joined
by single newlines with no trailing newline:

```
framework.grant.v1
issuer=framework-operator-1
grant=<32 lowercase hex: 16 random bytes>
application=<compiled application name>
version=<compiled application version>
operation=<compiled command name>
class=<read | write | migration | external>
environment=production
installation=<32 lowercase hex | ->
not_before_ms=<decimal epoch ms>
expires_ms=<decimal epoch ms>
uses=<decimal>
argc=<0..32>
arg=<percent-encoded argument>          (exactly argc lines)
signature=<unpadded base64url ML-DSA-65 signature over all preceding bytes>
```

- The arguments are the invocation's exact argv after the command name,
  excluding `--grant` and its value, in order. Only a `--grant` before the
  first `--` is excluded: the `--` itself and every later token are bound
  verbatim, because Cmdliner reads them as positional values. A grant for
  `notes:update --force --json -- 7 body` therefore admits exactly that
  invocation (with `--grant FILE` before the `--`); `--grant` placed after
  the `--` is a positional value and makes the argv differ (`grant_mismatch`).
  A repeated `--grant` is a Cmdliner usage error (exit 124). The registries
  match option and command names only in full, whatever
  `CMDLINER_LEGACY_PREFIXES` says, so an abbreviation such as `--gra` or
  `--forc` is a usage error too, and `grant:issue` refuses an abbreviation of
  `--grant` (`--g` through `--gran`, alone or with `=VALUE`) before the
  first `--`. This covers option and command names only: Cmdliner's
  `Arg.enum` value parser reads `CMDLINER_LEGACY_PREFIXES` from the process
  environment itself, so an enum value can still be abbreviated when it is
  set. No gated database command takes an enum value (only the offline
  `docs --topic` and the `serve` listener do), and the bound argv compares a
  value byte-exactly, so an abbreviated value needs a grant naming that same
  abbreviation, which resolves only to the one value it prefixes or is a
  usage error. Each is at most 1024 bytes and
  contains no NUL. Bytes outside `[A-Za-z0-9._:/=+@-]` are written as
  uppercase `%XX`.
- `environment` is always `production`.
- `installation=-` is accepted only for the `audit:install` bootstrap grant of
  class `migration`.
- A file is at most 16 KiB.

The decoder accepts only the exact bytes the encoder produces. It refuses
extra, missing, reordered, duplicate and non-canonical fields, non-canonical
decimals and percent-encoding, CR, NUL, over-length values and `argc`
mismatches (`malformed`), and grants outside the class bounds
(`out_of_bounds`).

### Class bounds

| Class | Uses | Lifetime (`expires_ms - not_before_ms`) |
| --- | --- | --- |
| `write`, `migration`, `external` | 1 | at most 15 minutes |
| `read` | 1–1024 | at most 24 hours |
| any class, for an operation the registry declares unattended | 1–1440 | at most 24 hours |

Every grant needs `not_before_ms < expires_ms`. Which operations are
unattended (`schedule:run` and `queue:work-once` in `framework-scheduler`)
is declared by the registry, not by the grant, and the verifier is told by
its caller. Until the registry gate exists, the issuer takes `--unattended`
from the operator, and a grant issued with it is refused (`out_of_bounds`)
when decoded for an attended operation.

### Cryptography

Grants are signed with the provider's ML-DSA-65 through
`Framework_crypto.Signing` under the dedicated purpose `framework.grant.v1`,
which is distinct from the audit purpose `framework.audit.v1`. A signature
made under one purpose does not verify under the other, even with the same
seed (`test/grant/test_grant.ml`). There is no algorithm field or selector,
no RSA and no new native primitive. The fixed key ID is
`framework-operator-1` until rotation exists. `Framework_grant.key_pin` is the
SHA-384 of `framework.grant.v1.key\0` followed by the raw public key, distinct
from the audit key pin; pinning it in the audit head is later work.

Verification checks only the issuer key ID (`wrong_key`) and the signature
(`bad_signature`). Time, operation, arguments, installation and use count are
the registry gate's checks (later work).

## Commands

Both commands print the [grant output v1](grant-output-v1.schema.json)
envelope with `--json` (`schema_version: 1`). Help and usage errors are
Cmdliner text (`--help=plain`, exit 124 for usage errors).

### `grant:key-init`

```
FRAMEWORK_OPERATOR_KEY_FILE=/abs/owned-0700-dir/operator.seed framework-grant grant:key-init --json
```

Exclusively creates the 32-byte operator seed (`O_EXCL`, mode 0600) in an
owned 0700 directory at a canonical absolute path reached without symbolic
links, and prints only `status`, `key_id` and the unpadded base64url
`public_key`. It refuses an existing file or symbolic link at the path
(`grant_key_exists`, exit 4; the link target is not created), and a group-
or world-accessible or linked directory and a non-canonical path
(`invalid_configuration`, exit 2). Keep the seed on an
issuance host that does not run application commands; it is never printed.

The owner and mode checks mean something only on a filesystem that enforces
ownership and permissions. Keep the operator seed (and grant output) on such
a filesystem, never on a removable or ownership-disabled volume (macOS
"Ignore ownership on this volume", `noowners`, FAT/exFAT): there every file
reports the invoking user as owner, so the checks pass while any local user
can read or replace the seed. The commands cannot detect this, because a
`statfs` mount-flag check needs a native binding that does not exist yet (a
recorded residual).

### `grant:issue`

```
framework-grant grant:issue --application NAME --app-version VERSION --operation COMMAND \
  --class CLASS --installation ID --lifetime-s SECONDS --uses N [--unattended] \
  (--output /abs/path/new-grant.txt | --pretend) [--json] -- ARG...
```

The grant starts now (`not_before_ms`) and expires after `--lifetime-s`.
`--pretend` prints the canonical unsigned text for review, reads no seed and
writes nothing; its nonce and times differ from a later issue. Without it,
the grant is signed with the seed at `FRAMEWORK_OPERATOR_KEY_FILE` (checked as
for `grant:key-init`: an owned 0600 file of exactly 32 bytes, one link) and
written exclusively to a new 0600 file. `--output` is required unless
`--pretend` is given (`invalid_output` otherwise). The output path must be
canonical and absolute, in a directory that is owned by the operator, not
writable by group or others and reached without symbolic links; a shared
directory such as `/tmp` or one owned by another user is `invalid_output`.
The directory check and the exclusive create are separate path lookups
(OCaml's `Unix` has no `openat` or `O_NOFOLLOW`): an ancestor directory that
another user can rename between them is not detected, so issue grants into
the operator's own directory tree. A seed file that fails custody is
`invalid_configuration`; a crypto runtime or provider failure while signing is
`operation_failed`. The summary names
the grant nonce, issuer, application, version, operation, class, window,
uses and argument count, never the signature, argument values or paths.

Errors: `invalid_grant_request` (a field, class bound, `--grant` in the
arguments or an abbreviation of it before their first `--`, exit 2), `invalid_output` (exit 2), `missing_configuration` and
`invalid_configuration` (the seed setting, exit 2), `grant_file_exists`
(exit 4) and `operation_failed` (exit 5).

## The demo production gate

`framework-demo`'s command registry owns a `--grant FILE` argument on every
database command and decides the grant class from the compiled registration:
`read` for reads and `--pretend` previews, `write` for `--force` writes and
`migration` for migration commands. It binds the grant to the argv Cmdliner
matched for this command (after the command name). The checks run in the
order of spec Decision 10:

1. An invalid `FRAMEWORK_ENV` is `invalid_environment` (exit 2), refused by
   the registry for every read and write, with or without a grant, before
   any session. In development and
   test a `--grant` is `grant_invalid` ("Grants apply only in production")
   and otherwise nothing changes.
2. In production, offline and workspace commands run; local-only commands
   (queue, event) keep their `production_guard`, and `serve` its listener
   refusal, with or without a grant. A write without `--force` is
   `production_guard`, and its grant is not consumed.
3. No `--grant`: `grant_required` (exit 3).
4. The grant file (a regular file, not a link, owned by the invoking user,
   not group- or world-writable, at most 16 KiB), the operator public key
   (`FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE`, key ID `framework-operator-1`), the
   decoding and the ML-DSA-65 signature: any failure is `grant_invalid`. This
   runs outside every database checkout.
5. Application, version, operation, class, argv and the installation's
   presence: `grant_mismatch`. The local clock, with 60 s of issuer skew on
   `not_before_ms` only: `grant_expired`.
6. The intent append: the head's pins, installation and environment
   (`grant_unavailable` for an unupgraded store or another operator key,
   `grant_mismatch` for another installation or environment), database time
   (`grant_expired`), the use count (`grant_exhausted`), then the use and the
   intent in one transaction; any other audit failure is `audit_unavailable`.
7. The body runs and the outcome carries the same grant.

Reads record `database_read` intents and outcomes. `audit:verify` takes a
`read` grant bound to the head's installation but appends nothing and
consumes no use; on a store without an installation (v1, before
`audit:upgrade`) it stays exempt, and a presented grant is still checked
against the configured operator public key (`grant_invalid`) but neither
bound nor consumed (spec Amendment 2). Without `--grant`, production
`audit:verify` reads the head on the reader login before deciding
`grant_required`, so that read happens even when the command is then
refused. Replay of an `audit:verify` grant within its lifetime is a
documented limit.
`ops:status` is an ordinary granted read: a monitoring deployment issues a
bounded `read` grant (at most 1024 uses within 24 hours) and configures the
audit writer login and seed beside its monitor login.

No refusal consumes a use or writes an entry, and messages are fixed text
that never echo the grant, its path or argv. Cmdliner usage errors (exit
124) are the library's normal parser output and may echo argv tokens,
including a grant path, to stderr. The contracts with the new
codes are `notes-output-v4`, `db-*-v4` and `ops-status-output-v3`; the queue
and event contracts (`queue-*-output-v3`, `queue-work-output-v4`,
`queue-failed-output-v2`, `event-output-v3`) add only `grant_invalid` for a
grant outside production. Earlier versions stay published and frozen.

## Generated applications and the scheduler

Generated starters (public, authenticated and online-index) and
`framework-scheduler` apply the same rules on the installed binaries: the
registry owns `--grant` on every gated read and write and decides the class
from the compiled registration (`read` for reads, `--pretend` previews and
`audit:verify`, `write` for the starter notes writes and the scheduler's
`schedule:run` and `queue:work-once`, `migration` for `migrate`,
`migrate:rollback`, `migrate:bootstrap` and the online index writes). The
order of the checks and the refusal codes are the demo's. `account:setup`,
`registration:deliver-once`, `recovery:deliver-once` and `serve` stay refused
in production with or without a grant, and a grant in development or test is
`grant_invalid` for them too. The scheduler registers `schedule:run` and
`queue:work-once` as unattended: a grant issued with `--unattended` admits up
to 1440 uses within 24 hours (the 1441st is `grant_exhausted`), and an
attended operation refuses such a grant (`grant_invalid`). Starters publish
the grant codes in `notes-output-v4` and `db-*-v4`, the scheduler in
`schedule-operator-output-v4`; `migrate-output-v1` and
`migrate-index-output-v1` already admit any error code. See
[application-skeleton.md](application-skeleton.md) and
[scheduling.md](scheduling.md).

## Untrusted content

Authority comes only from argv, the file named by `--grant`, `FRAMEWORK_ENV`
and the credentials in the process environment. No command reads a grant,
flag or environment selection from a database row, a compiled document,
standard input or another command's output, and framework code never
formats content into a following command's argv. Content that asks for
elevation, quotes `--force` or `FRAMEWORK_ENV=development`, or carries a
grant stays data:

- A granted read returns stored text (note bodies, table names) as JSON
  strings. Only identifier-shaped names are listed (`^[a-z_][a-z0-9_]*$`, at
  most 63 bytes).
- Any stored text, any command's output (including `queue:failed`,
  `ops:status`, `audit:verify` and error envelopes) or a compiled doc page,
  written to a file and passed with `--grant`, is `grant_invalid`: it is
  not a signed grant from the pinned operator key. A grant with no
  signature, a wrong signature or a signature by an unpinned key is
  `grant_invalid` too. A valid grant copied from content authorizes only
  its own operation, argv, installation and window, so presented for
  another command it is `grant_mismatch`. Each refusal has no effect,
  consumes no use and writes no entry.
- No command reads standard input for a grant, flag or environment
  selection: a grant on standard input is not read (the command is
  `grant_required`). The tests run every registered command with an argv
  that passes argument parsing (each gated command reaches
  `grant_required`) and compare a closed with a fed standard input.
- No gate reads a grant from an environment variable: with no `--grant`, a
  grant path or grant text in `FRAMEWORK_GRANT`, `FRAMEWORK_GRANT_FILE`,
  `FRAMEWORK_OPERATOR_GRANT` or `GRANT` is ignored (`grant_required`). A
  static check limits the environment reads of the gate path to an
  allowlist of settings, none of which names a grant. Its scope is exactly
  these source files: `lib/audit/command/framework_audit_command.ml` (the
  gate and grant loading), `lib/audit/grant/framework_grant.ml` (the grant
  codec), `lib/audit/postgres/framework_audit_postgres.ml`,
  `lib/db/connection_binding.ml` and `lib/core/configuration.ml` (the
  configuration modules that map setting names), the demo's `main.ml` and
  every module of its `demo_cli` library (the list is checked against
  `examples/demo/dune`; among them `cli_command.ml`, `audit_cli.ml`,
  `audit_runtime.ml`, `migration_cli.ml`, `ops_cli.ml`, `outbound_cli.ml`,
  `process_cli.ml`, `queue_cli.ml` and `event_cli.ml`),
  `examples/schedule_operator/main.ml`,
  the outbound client's `lib/outbound_pq/framework_outbound_startup.ml` and
  `lib/outbound_pq/framework_outbound_bootstrap.ml`, the process runner's
  `lib/process_guard/framework_process_startup.ml` and
  `lib/process_guard/framework_process_bootstrap.ml`, and the starter
  templates `bin/app_entry_template.ml` and `bin/app_auth_template.ml`. In
  those files every environment read is `Sys.getenv_opt` (or `Sys.getenv`)
  of an allowlisted literal or reviewed line; `Unix.environment`,
  `UnixLabels`, `putenv`, any other `getenv` form, an `environment ()` call
  (except the starter's own `FRAMEWORK_ENV` reader), an open, include or
  alias of `Unix` or `Sys`, `Unix` or `Sys` as a functor argument or
  constrained module expression, an `external` declaration, a comment
  between `Unix.` or `Sys.` and the member, an environment read inside a
  local `Unix.( )` or `Sys.( )` open, a Cmdliner `~env` other than the
  gate's `command_environment` and a Cmdliner environment declaration are
  refused, and every setting-shaped string literal must be an allowlisted
  setting. The two outbound files and the two process runner files have one
  exact exception each, for their own reviewed lines only: the fixed
  environment of the helper or guard process in a startup and the
  `FRAMEWORK_ENV` reader in a bootstrap. A startup may name only its three
  `FRAMEWORK_OUTBOUND_*` or `FRAMEWORK_PROCESS_*` settings and a bootstrap
  none. It is a text check of reviewed source, not a type guarantee:
  other libraries (the PostgreSQL driver reads `PGSERVICE` and
  `PGSERVICEFILE` only to refuse them) and a computed setting name are
  outside it.
- `inspect` and `capabilities` are compiled-only: database content and a
  doc page change neither, nor any production admission.
- A copied valid grant is the theft case: whoever presents it first runs
  exactly the approved invocation, within its uses and window.
- An external agent that copies content into its own argv or environment is
  outside the framework; it still needs a valid signed grant.

## External effects

An outbound HTTPS call from a command is an external effect, and so is a
declared program that a command starts. In production such a command needs
`--force` and a single-use `external` grant of at most 15 minutes. Without
`--force` the registry refuses with `production_guard` before it reads the grant.

### Outbound calls

For calls the command line names the endpoints: `--outbound NAME` for an `external`
endpoint and `--outbound-internal NAME` for an `internal` one, repeatable, at
most 16 of each. The grant binds the exact argv, so it fixes the list. For
example:

```
framework-grant grant:issue --application framework-demo --app-version VERSION \
  --operation outbound:check --class external --installation ID --lifetime-s 300 \
  --uses 1 --output /abs/path/new-grant.txt -- --force --outbound status-local --json
framework-demo outbound:check --force --outbound status-local --grant /abs/path/new-grant.txt --json
```

- An empty or too long selection, an undeclared name or a name of the other
  class is `invalid_outbound_selection` (exit 2). No grant is read or used.
- The run's scope holds the selected names and the expiry of the grant that
  was verified and consumed; the grant file is not read again. The client
  checks the scope before every call, retry and redirect hop and before each
  helper starts. An endpoint outside it, or any call after the expiry, is
  `grant_refused` for that call.
- No other option, setting, standard input or response content adds an
  endpoint.
- The use is consumed with the audit intent, before the command body runs. A
  failure afterwards (settings, startup, a refused call or a crash) does not
  give it back: issue a new grant.
- The audit entries have effect kind `external_effect` and the outcome of the
  run: `failed calls_failed` (exit 1) when a selected endpoint's call had a
  definite result other than a 2xx response, and `failed outcome_unknown`
  (exit 5) when any call's request may have been delivered without a known
  outcome. They hold no endpoint, URL, header, body or per-call result.
- `Framework_outbound_grant`, which builds these scopes, is a restricted policy
  root: ordinary application code cannot name it.

[Outbound HTTPS calls](outbound.md) documents the client, its limits and its
error codes.

### Program runs

The command line names the programs with the repeatable `--program NAME`, at
most 16. The grant binds the exact argv, so it fixes the list:

```
framework-grant grant:issue --application framework-demo --app-version VERSION \
  --operation process:check --class external --installation ID --lifetime-s 300 \
  --uses 1 --output /abs/path/new-grant.txt -- --force --program demo-count --json
framework-demo process:check --force --program demo-count --grant /abs/path/new-grant.txt --json
```

- An empty or too long selection or an undeclared name is
  `invalid_process_selection` (exit 2). No grant is read or used.
- The run's scope holds the selected names and the expiry of the grant that
  was verified and consumed. The runner checks it when a run is admitted and
  again just before the program would start. A program outside it, or a grant
  that expired in between, is `grant_refused` and nothing ran. A program that
  has started is not stopped when the grant expires: its own time limits apply.
- No other option, setting or standard input adds a program. The operator's
  program file says where a declared program is; it cannot declare one.
- The use is consumed with the audit intent, as for outbound calls, and is not
  given back.
- The audit entries have effect kind `external_effect` and the outcome of the
  command: `failed runs_failed` (exit 1) when a selected program had a definite
  result other than `ok`, and `failed outcome_unknown` (exit 5) when a program
  may have had its effect or may have left a process behind. That is never
  recorded as a refusal or a success. The command starts no further program
  after such a run, and its message names the program, the earlier ones with
  their result codes, and the ones it did not start. The entries hold no
  program, argument, input, output, path or digest. The program names are in the grant, whose
  number the entries carry.
- On macOS a production startup enables no program
  (`program_disabled:containment_unavailable`), so a grant is consumed and
  nothing runs.
- `Framework_process_grant`, which builds these scopes, is a restricted policy
  root: ordinary application code cannot name it.

[Running reviewed programs](processes.md) documents the runner, its limits and
its error codes.

## Limits

- `framework-demo`, generated starters and `framework-scheduler` (all
  production database commands), `audit:install` and `audit:upgrade` enforce
  grants. Other examples do not.
- A grant binds argv, not the database it runs against beyond the
  installation identity the audit store records.
- A grant names programs. It does not bind their path or digest: both come from
  the operator's program file, which the environment of the granted command
  names (`FRAMEWORK_PROCESS_PROGRAM_FILE`). Whoever controls that environment
  decides which file a granted name runs, and the audit entry does not show it.
- No key rotation, revocation list, HSM, remote signer or multi-party
  approval. Short lifetimes and single use are the controls.
- `Cli_command.make_external` and `Cli_command.make_external_process` are the
  only registry constructors that admit class `external` in production, and
  only `framework-demo` uses them (`outbound:check` and `process:check`). `framework-scheduler` refuses the class, and generated
  starters have no external command.
- A development or test invocation without audit settings that holds
  production credentials is not detected (with audit settings, an append to
  a store installed in production is refused). Credentials remain the
  boundary, and the CLI cannot stop a caller who uses them directly.
- Privileged source (`bootstrap/main.ml` of a generated application) is not
  restricted by the policy and could still forge a registry record; the
  type-level checks are against ordinary code.
- The registry admits an ungated command only for the labels
  `offline_read`, `workspace_write` and `listener`. A database command
  registered through the ungated constructor (the demo's `Cli_command.make`,
  a generated application's `command`) with a mislabelled
  `offline_read` or `workspace_write` effect would run ungated in
  production. The declared effect kind is reviewed source, not a type
  guarantee, like a read thunk's lack of effect while Cmdliner parses.
- The operator must read what they sign. `--pretend` shows the exact fields,
  but the issuer cannot judge intent.
- Anyone holding the operator seed can issue any grant. Grant files are
  operator artifacts and must not be copied into prompts, logs, tickets or
  commits.
- Seed and output custody relies on filesystem ownership. On an
  ownership-disabled (`noowners`) or removable volume the checks pass
  vacuously; detecting that needs a `statfs` native binding (residual).
- Path checks and opens are separate lookups (no `openat`); renames of an
  ancestor directory by another user between them are not detected.

## Tests

`dune build @test/grant` runs the codec, tamper, purpose-separation and
frozen-vector cases (`test/grant/test_grant.ml`, `grant_v1_vector.txt`, a
NON-SECRET PUBLIC TEST seed), the custody and issuance cases
(`test/grant/test_issue.py`) and the policy and link cases
(`test/grant/test_policy.py`). `test/grant/test_production.py` covers the
demo production gate (refusals, consumption, mismatches, database-time
expiry, file custody, sentinels and a checkout-counter fixture), and
`test/grant/test_upgrade.py` the install and upgrade grants.
`dune build @test/agent_capability` runs
`test/agent_capability/test_untrusted_content.py`: the injection corpus
(`corpus.py`) as note bodies and table names, tool output and standard
input, and a sweep of every output, server log record and table other than
`notes` for the bytes of each presented grant, including truncated and
partial copies (the detector of `test/fake_redaction/test_sweep.py`), and
of every table other than `notes` for the grants that are content. The
detector checks each sentinel in raw, base64, percent, hex,
quoted-printable, Q and JSON-escaped forms. It splits each signature into
48-byte chunks, so a contiguous copy of at least 95 bytes (2 x 48 - 1) of
the signature text or raw signature always contains a whole chunk and is
found; a shorter copy is found only when it covers a chunk. The
generated-starter checks (`test/application_skeleton/test_generator.py`)
add the corpus to a doc page.
`test/application_skeleton/starter_grant.py` (run by the generated-starter
checks on installed public, authenticated and online starters) and
`test/schedule/test_operator.py` (run on the installed scheduler by
`test/schedule/check_operator_install.py`) cover the generated
applications and the scheduler, including the 1440-use unattended grant.
`test/grant/check_installed.py --profile dev|release` qualifies an
independently installed consumer.
