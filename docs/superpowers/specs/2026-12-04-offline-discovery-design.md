# Offline application discovery

2026-12-04. This design follows the completed browser-delivery milestone. The user authorized AI-native development and continuous implementation. A fresh independent builder check found one startup-boundary question, resolved below. The companion two-task implementation plan has been self-reviewed against the current CLI and library interfaces.

## Intent and alternatives

Provide `framework-demo inspect --json` so an agent can discover the compiled application's route, migration and command contracts without running application operations. This advances the developer-facing acceptance items in `.audit/agent-workflow/acceptance-audit.md`; it does not complete runtime AI, MCP, an agent kit or operator authorization.

Use the same typed declarations that register commands, assemble routes and register migrations. A handwritten second manifest would drift. Executing handlers or reflecting compiler artifacts during discovery would add authority and unstable implementation details. A pure projection of explicit declarations fits the existing three-facade build boundary and CLI v1 envelope.

Inspection is local static metadata. It does not prove that a declared operation is safe, authorize its execution, report live database state or attest dependencies. Descriptive route text remains untrusted data. Default PQ/no-RSA requirements remain unchanged, including the closed production listener and database TCP path.

## Shared command registration

Add private reviewed `examples/demo/cli_command.{ml,mli}` to the existing `demo_cli` library. No new package, public ordinary facade or runtime dependency. It owns an abstract command descriptor, a metadata-only context and the conversion to Cmdliner registration. The descriptor holds documentation and a term; the context holds only immutable application identity and command metadata, never terms, closures, capabilities or environment values.

Exact interface:

```ocaml
type effect_kind = Offline_read | Database_read | Database_write | Workspace_write | Listener
type variant = No_variant | Pretend_database_read
type metadata = private {
  name : string;
  effect_kind : effect_kind;
  json_output : bool;
  variant : variant;
}
type context
type t
type error = Invalid_command_registry
val make : name:string -> doc:string -> effect_kind:effect_kind -> json_output:bool ->
  variant:variant -> (context -> int) Cmdliner.Term.t -> (t, error) result
val lift : int Cmdliner.Term.t -> (context -> int) Cmdliner.Term.t
val group : name:string -> version:string -> t list -> (int Cmdliner.Cmd.t, error) result
val application : context -> string * string
val commands : context -> metadata list
```

The OCaml type, field and label use `effect_kind` because `effect` is a keyword in the pinned compiler. The JSON key remains `effect`.

`make` checks the command name is 1..64 ASCII bytes matching `[a-z][a-z0-9_]*([-:][a-z][a-z0-9_]*)*`. `Pretend_database_read` is valid only with a Database_write default. `group` admits at most 128 commands, requires at least one command, rejects duplicate names before any Cmdliner group construction, and validates its application name with the same grammar. Version is 1..64 ASCII bytes from letters, digits, dot, plus, underscore and hyphen. Tests cover each exact boundary. Invalid definitions return the closed error without echoing their contents.

Convert all current command registrations to this descriptor, preserving existing terms, names, arguments, help, exit codes and output. `lift` maps an already-built ordinary term into a context-ignoring function; constructing or listing descriptors must not evaluate that term. The inspect term returns a function of the metadata context. `group` first computes a sorted immutable metadata context from the single descriptor list, then supplies that context to the selected term at Cmdliner evaluation time. Include inspect itself in that list. This avoids a second registry, mutable forward reference or cyclic lazy term. A test term that increments a counter or raises on evaluation must remain untouched while another command is selected and while metadata is inspected.

Construction of the descriptor or group can fail before argument parsing. The real entrypoint then writes exactly `invalid_command_registry: Invalid command registry\n` to stderr and exits 2, with empty stdout. This pre-parse configuration error has no `--json` promise. Valid-registry help/version/parser behavior remains Cmdliner's text contract. Do not silently fall back to a reduced executable command set.

The runtime handler guards remain authoritative. Effect labels describe reviewed metadata, not inferred effects. For example, a database_read preview may still acquire a live advisory lock. Correct the existing `--force` help to say it overrides the production environment guard and does not grant operator authorization; preserve the flag's behavior.

## Inspector and wire contract

Add private `examples/demo/discovery.{ml,mli}`. It projects a checked command context, the same assembled `Http.t` used by `serve`/`routes`, and the existing compiled migration manifest. It uses `Cli_output.emit`; factor a pure route-entry encoder out of `Cli_output.routes` so existing routes text and JSON bytes stay unchanged. The new projection must not print incrementally while assembling data. Its narrow interface is:

```ocaml
val inspect : json:bool -> Cli_command.context ->
  routes:(Framework_http.Http.t, unit) result ->
  migrations:Framework_migrate.Migration.manifest -> int
```

Use `Cli_output.route_entry : Framework_http.Http.manifest_entry -> Yojson.Basic.t` as the shared pure encoder, with existing text printing remaining solely in `Cli_output.routes`.

`inspect` takes only `--json` and normal Cmdliner options. It uses the existing v1 envelope with operation `inspect`. The success data is exactly:

```json
{
  "manifest_version": 1,
  "application": {"name": "framework-demo", "version": "0.1.0-dev"},
  "routes": [],
  "migrations": [],
  "commands": []
}
```

Application identity comes from the same `group` arguments as Cmdliner's name/version. Route items keep the complete existing `routes --json` item shape and ordering. Routes remain bounded by the existing 256-entry declaration registry and existing string limits. No new URL or HTTP method grammar is introduced.

Migration items contain exactly `version`, `name`, `checksum`, and boolean `reversible`, in existing ascending version order. Use `Migration.entries/version/name/checksum` and only the presence of `Migration.down`; never render or export SQL. Retain the existing bound of 1,024 entries, 14 ASCII digit version, 63-byte identifier name, and 64 lowercase hexadecimal checksum. Empty migrations are lawful. The shipped applied migration checksum stays unchanged.

Command items contain exactly `name`, `json_output`, `effect`, and `variants`, sorted by bytewise name. Effects encode as `offline_read`, `database_read`, `database_write`, `workspace_write`, `listener`. A No_variant produces `[]`; Pretend_database_read produces exactly `[{"flag":"--pretend","effect":"database_read"}]`. No argument reflection, invocation payload, documentation body, module name, source path or runtime handle is included.

Registration/effect mapping for the resulting twelve commands:

| Commands | Default effect | JSON | Variant |
| --- | --- | --- | --- |
| inspect, routes | offline_read | true | none |
| serve | listener | false | none |
| migrate, migrate:rollback | database_write | true | --pretend / database_read |
| migrate:status, notes:list, notes:find | database_read | true | none |
| make:migration | workspace_write | true | none |
| notes:create, notes:update, notes:delete | database_write | true | none |

A failed route assembly emits the existing v1 error envelope for operation inspect, code `invalid_route_registry`, message `Invalid route registry`, exit 2, with no partial data. The projection accepts a typed result from route assembly; it does not catch arbitrary exceptions and relabel fatal failures. An already-validated command context cannot contain an invalid registry. Compiled migration initialization remains trusted configuration and its existing validation behavior is unchanged.

With `--json`, stdout is exactly one compact envelope plus newline. Without it, use the existing `Cli_output.emit` text success convention (`inspect` followed by pretty JSON) and stderr convention for errors. Repeated inspection must be byte-identical in the same built application, including from an unrelated read-only working directory and with invalid/sentinel FRAMEWORK environment values. Assembly uses compiled constants and constructors only. Framework inspection runs no Eio runner, opens no database connection or listener, performs no filesystem inspection or shell execution, reads no framework configuration/credentials and evaluates no application operation.

## Startup boundary and builder-check resolution

The offline guarantee concerns framework discovery after normal dependency initialization, and robustness to the specified `FRAMEWORK_*` configuration values. It is not process isolation from linked libraries, loaders or all ambient settings. The existing executable links Caqti Eio; its pool module parses `CAQTI_POOL_MAX_SIZE` at module initialization. An invalid value may stop the process before Cmdliner runs. The driver registers at startup, and compiled migration initialization may call pure `Schema.sql` to compute an already-required checksum. These existing initializers do not establish a live database connection. The new inspection projection must not render SQL or initialize runtime services itself.

This is the controller's resolution of the fresh builder check at `.audit/agent-workflow/offline-discovery-builder-check.md`: preserve the current linked executable and startup behavior, qualify hostile framework settings, and document the dependency-environment limitation. A hermetic inspection executable independent of database-library initialization would require a separately designed package/entrypoint split. Do not sanitize process-wide dependency settings silently, patch Caqti, or claim such isolation here. Tests keep dependency settings valid/absent and explicitly identify the `FRAMEWORK_*` sentinel scope. This decision costs a documented limitation under malformed dependency environment, not a change to command authorization.

## Schema and validation

Publish `docs/inspect-output-v1.schema.json`, a closed Draft 2020-12 operation schema. Keep `docs/cli-output-v1.schema.json` compatible. This operation version describes the current GET/HEAD and Safe_method declaration vocabulary. A later account milestone introducing POST and required CSRF must explicitly evolve the closed manifest/schema contract with a version decision and migration evidence; do not silently broaden a published v1 operation while claiming its original contract unchanged. The CLI envelope version and inspect manifest version are separate. The operation schema fixes operation/manifest versions, application shape, array bounds, item properties, enums, scalar patterns and success/error separation. Enforce additionalProperties false throughout. Public/protected access variants keep their existing reason/policy distinction. Existing route names/policies use the exact Declaration identifier grammar and 64-byte bound; paths are canonical and bounded at 256; public reasons are nonempty printable ASCII with at least one non-space and at most 128 bytes. These metadata scalars are ASCII, so schema character and byte limits coincide. Do not silently extend that fact to future Unicode fields. Use the actual Declaration grammar, including rejection of dot segments, rather than inventing a second broader route grammar. Treat pattern as a search assertion, as JSON Schema specifies; do not silently use Python fullmatch to make a weak published pattern appear stricter. Whole-string ASCII constraints must reject a trailing newline as well as embedded controls. Use portable ECMA-262-compatible expressions and explicit negative constraints where needed, and include a final-newline counterexample for every whole-scalar grammar.

Avoid adding a runtime or network dependency for tests. Add one test-only Python helper supporting only the finite schema keywords actually used by this document, rejecting unknown keywords and nonlocal references. Keep local references acyclic. Exercise valid and malformed values for each supported assertion keyword, especially boolean versus integer and additional properties. JSON Schema numeric equality is value-based, so the helper must accept a number with zero fractional part for integer and distinguish booleans from numbers in type/const/enum checks; Python bool being an int subclass is not the schema rule. Report this as a limited schema test helper without meta-schema conformance, not a general JSON Schema implementation. It must load the published schema rather than duplicate its field expectations. Separate fixture assertions provide independent expected content.

## Acceptance evidence and packaging

Tests must discriminate a copied constant manifest: build a separate uninstalled fixture with changed typed routes, a distinct migration manifest and a distinct command descriptor list, then require corresponding output and actual command registration. Exercise empty route/migration arrays, duplicate commands, count/name/version limits, invalid variant/default pairs, JSON escaping and rejected extra fields. Do not expose a test-only mutable registry in installed interfaces.

Compare inspect's route array to the unchanged routes command and its migrations to independent expected fixture values. Probe every registered name with help to verify discoverability and the declared JSON support; verify a renamed declaration changes both registration and metadata, with the old name no longer registered. Test inspect self-inclusion without evaluating any unrelated handler. Guard all subprocesses with short explicit timeouts.

Test JSON/text success and errors, unknown args/help/version, exact one-envelope output, hostile ambient configuration without sentinel disclosure, stable ordering, and no cwd changes. A successful offline probe and static call-graph review establish this bounded offline path; do not claim a generic effect-system proof.

Add a named `@test/discovery` Dune alias also required by runtest. Add explicit module declarations, reviewed privileged-source roles and the changed examples/demo/dune digest in config/demo-boundary.json. Preserve strict dependencies, full ordinary artifacts and fatal warnings 8/74. New helpers remain in the existing private CLI library; installed owner/unit sets remain unchanged. Run both full profiles and both complete actual installed-consumer drivers once on stable sources because the reviewed demo stanza changes, with all live database regression tests using owned private Unix clusters. Independent Linux qualification follows the exact committed archive.

Document the implemented subset in AGENTS.md and a discovery guide: inspect declarations, review intended changes, generate or edit typed source, register explicitly, run focused/full verification, and separately authorize effects. Metadata output and --force are never operator authorization. Update only relevant acceptance evidence; resource/job/package discovery, request schemas, docs retrieval, action grants/audit and runtime model/MCP adapters stay separate milestones.

## Schema references checked for this design

[JSON Schema validation 2020-12](https://json-schema.org/draft/2020-12/json-schema-validation), sections 6.1.1–6.1.3 and 6.3.3, defines integer and equality assertions and non-implicitly-anchored pattern matching. [The official regular-expression guide](https://json-schema.org/understanding-json-schema/reference/regular_expressions) identifies the portable ECMA-262 subset. These support the bounded helper contract; they do not certify it as a general validator.
