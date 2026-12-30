(** Reviewed command-line composition for the operator audit, shared by the
    demo, generated applications and the scheduler example: the invocation
    reference and fatal boundary, the audited write gate, signing-seed
    custody and the [audit:key-init], [audit:verify] and [audit:install]
    operations. Privileged: ordinary application code is refused by policy.

    Every audit entry field is a typed label, a compiled command name, an
    envelope error code, the invocation trace or a decimal. Nothing here
    records or prints argv, environment values, URLs, paths, messages or
    exception text. Signing and verification run outside every database
    checkout. [Commit_unknown] and every other append error is a definite
    failure for the caller and is never retried. *)

(** [FRAMEWORK_AUDIT_KEY_FILE]: the private 32-byte signing seed, a 0600
    file in an owned 0700 directory at a canonical absolute path. *)
val key_file_setting : string

(** [FRAMEWORK_AUDIT_PUBLIC_KEY_FILE]: the unpadded base64url public key
    printed by [audit:key-init], for [audit:verify]. *)
val public_key_setting : string

(** [FRAMEWORK_AUDIT_WRITER_DATABASE_URL] and
    [FRAMEWORK_AUDIT_READER_DATABASE_URL]. *)
val writer_setting : string
val reader_setting : string

(** [FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE]: the unpadded base64url operator
    public key printed by [grant:key-init], with the custody checks of
    [FRAMEWORK_AUDIT_PUBLIC_KEY_FILE]. [audit:install] and [audit:upgrade]
    pin it in the audit head. *)
val operator_public_key_setting : string

(** The fixed key ID [framework-audit-1], until rotation exists. *)
val key_id_text : string

(** {1 Invocation reference and fatal boundary} *)

(** The invocation reference drawn by [eval]: the trace of every audit entry
    of this invocation and of the fatal line. [None] before [eval] or without
    entropy. *)
val reference : unit -> Framework_core.Trace_id.t option

(** [internal_error: Command failed unexpectedly (reference <32 hex>)], or the
    original fixed line without a reference. No trailing newline. *)
val fatal_line : Framework_core.Trace_id.t option -> string

(** The fatal boundary. Draws 16 bytes from the OS entropy source into the
    invocation reference (an unsupported [EIO_BACKEND] leaves none), then
    runs [evaluate]. An escaped exception closes stdout, prints only
    [fatal_line] on stderr and returns 125. *)
val eval : (unit -> int) -> int

(** The environment the reviewed registries give Cmdliner's evaluation
    ([Cmdliner.Cmd.eval' ~env]): [Sys.getenv_opt], except that
    [CMDLINER_LEGACY_PREFIXES] always reads as unset. Option and command
    names then match only when given in full, so an abbreviation such as
    [--gra] for [--grant] or [--forc] for [--force] is a usage error (exit
    124) rather than an option the bound argv (step 7 of spec Decision 10)
    would keep as an ordinary argument. This covers option and command
    names only: Cmdliner's [Arg.enum] value parser reads
    [CMDLINER_LEGACY_PREFIXES] through [Sys.getenv_opt] itself, ignoring
    [~env], so an enum value may still be abbreviated when the caller's
    environment sets it. No gated (non-[`Local]) database command term uses
    [Arg.enum] (only offline [docs] and the [serve] listener do), and a bound
    argv compares the value byte-exactly as written, so an abbreviated value
    needs a grant naming that same abbreviation, which resolves to the one
    value it prefixes or is a usage error. *)
val command_environment : string -> string option

(** {1 The audited write gate} *)

(** Whether one parsed invocation is audited, decided from its parsed
    arguments and [FRAMEWORK_ENV] before any effect. [mutation] is false for
    a dry run; [production] says whether this invocation may change a
    production database (for example [--force]). Audited: a mutation in
    development or test, or a permitted mutation in production (an unset
    [FRAMEWORK_ENV] is production). Not audited ([None]): a dry run, a
    production mutation that the command's own guard refuses, and an invalid
    [FRAMEWORK_ENV], which every write command must refuse with
    [invalid_environment] before any effect. *)
val scope : mutation:bool -> production:bool -> Framework_audit.environment option

(** Why the gate refused an audited invocation. In production a store that
    predates operator grants (or lacks its operator pin) is
    [Grant_unavailable] and an invocation whose environment is not the
    installation's is [Grant_mismatch]; every other failure, and every
    failure in development and test, is [Audit_unavailable]. *)
type refusal = Audit_unavailable | Grant_unavailable | Grant_mismatch

(** Run one write command body. With [None] the body runs unaudited.
    Production always requires the audit; development and test run without
    entries only when neither [FRAMEWORK_AUDIT_WRITER_DATABASE_URL] nor
    [FRAMEWORK_AUDIT_KEY_FILE] is set, and any present setting makes the
    audit mandatory. An audited body runs only after its [intent] entry is
    appended; otherwise [refuse] renders the refusal ([audit_unavailable],
    [grant_unavailable] or [grant_mismatch], exit 4) and the body never
    runs. Afterwards the outcome is appended: 0 is [Succeeded],
    130 and 143 are [Interrupted], any other status is [Failed] with the
    last envelope code in [last_failure] (reset before the body; fallback
    [command_failed]), and an escaped exception is recorded as [Fatal] 125
    and re-raised with its backtrace. A failed outcome append prints
    [audit_incomplete: Audit outcome not recorded] and keeps the status. *)
val gate : application:string * string -> operation:string -> last_failure:string option ref ->
  refuse:(refusal -> int) -> Framework_audit.environment option -> (unit -> int) -> int

(** Run one read-class invocation [operation] without a grant: a
    registered database read or a [--pretend] preview, for registries that
    do not present operator grants yet (generated applications and
    framework-scheduler). [run] writes no entry. Before it runs, in
    production, and in development and test when an audit setting is
    present, the audit writer binding is probed
    ([Framework_audit_postgres.admits]). In production [run] runs only when
    the store admits work: a missing or invalid binding, a probe that fails
    and a store that predates operator grants (or an upgraded store whose
    [audit:upgrade] entry is not recorded) refuse through [refuse] before
    any effect with [Grant_unavailable]. In development and test a store
    that does not admit work yet is [Audit_unavailable], and a missing
    binding or failed probe runs [run] as before. An invalid
    [FRAMEWORK_ENV] runs [run], whose body refuses it.
    [audit:verify] is never refused: it is how the operator reads the
    installation identity an upgrade grant names. A read registered through
    the gated read builder reaches this only after Cmdliner has parsed it,
    so nothing of its effect runs before this call. *)
val gate_read : operation:string -> refuse:(refusal -> int) -> (unit -> int) -> int

(** {1 The command registry rule} *)

(** Whether a command with this declared effect label may be registered
    outside the reviewed gated builders (the demo's [make_read] and
    [make_write], a generated application's [read] and [write]): only
    [offline_read], [workspace_write] and [listener]. [offline_read] and
    [workspace_write] open no database connection. [listener] can: the
    starters' [serve] reads bindings and the demo's [serve --accounts]
    opens sessions in development and test, and its production refusal is
    in the command body, not in this rule. Every other label, [database_read], [database_write] and
    [database_write_*] included, must be a thunk behind the gate, and startup
    refuses an ungated one with [invalid_command_registry] (exit 2). *)
val ungated_effect_permitted : string -> bool

(** {1 Discovery: [capabilities --json]}

    The admission one registry constructor declares for a command, or for
    its [--pretend] variant, in production (spec Decisions 4 and 14).
    Development and test admit every registered command without a grant
    (Decision 10, step 3), so they are not parameters. Only compiled
    registrations build these values; nothing here reads configuration,
    files, the environment or a database.

    - [Admitted]: offline reads and workspace writes run with no grant.
    - [Granted]: a grant of [grant_class] for the exact invocation, with
      [--force] when [force]; [audited] when the invocation appends audit
      entries ([audit:verify] verifies a read grant but appends nothing);
      [unattended] for an operation the registry declares unattended. The
      use and lifetime bounds come from {!Framework_grant.bounds}.
    - [Bootstrap]: [audit:install], [--force] and a bootstrap [migration]
      grant ([installation=-]).
    - [Refused]: refused in production with or without a grant (local-only
      commands and listeners). *)
type admission =
  | Admitted
  | Granted of { grant_class : Framework_grant.grant_class; force : bool; audited : bool; unattended : bool }
  | Bootstrap
  | Refused

(** One command row: [name], its declared [effect_kind] label (the [effect] field), [development] and
    [test] [none], [production] from [production], and a [--pretend]
    [database_read] variant when [pretend] is [Some]. *)
val capability : name:string -> effect_kind:string -> production:admission -> pretend:admission option ->
  string * Yojson.Basic.t

(** The row of a command with an external effect (outbound-01), whose effect
    is [external_effect]: [endpoints] lists the [(name, class)] pairs it
    declares, class [external] or [internal]. *)
val external_capability : name:string -> endpoints:(string * string) list -> production:admission ->
  string * Yojson.Basic.t

(** The row of a command that starts declared programs (outbound-02), whose
    effect is [external_effect]: [programs] are their compiled entries
    ([Framework_process.Registry.manifest]). *)
val external_process_capability : name:string -> programs:Yojson.Basic.t list -> production:admission ->
  string * Yojson.Basic.t

(** The [data] of a [capabilities-output-v1] envelope ([capabilities-output-v2]
    with a row of [external_capability], [capabilities-output-v3] with one of
    [external_process_capability]): the [application],
    the fixed [grant] object and the rows in bytewise name order. [Error ()]
    for no row, more than 128 rows or a repeated name. *)
val capabilities : application:string * string -> (string * Yojson.Basic.t) list -> (Yojson.Basic.t, unit) result

(** Record one outcome with [append]. A definite failure or an ordinary
    exception prints the fixed [audit_incomplete] diagnostic and returns.
    Every exception [Framework_console_eio.is_shutdown] classifies is
    re-raised after the diagnostic. *)
val record_outcome : (Framework_audit.event -> (unit, unit) result) -> Framework_audit.event -> unit

(** {1 Operator commands}

    Each returns the [data] of an [audit-output-v4] envelope or a fixed
    failure for the caller to render. *)

type failure = { status : int; code : string; message : string }

(** [audit:key-init]: exclusively create the seed at [FRAMEWORK_AUDIT_KEY_FILE]
    and return its status, key ID and public key. *)
val key_init : unit -> (Yojson.Basic.t, failure) result

(** [audit:verify]: verify the whole chain with the reader login and the
    public key file, v1 entries before v2 entries. [expect_head] is the raw
    [--expect-head] value. The data names the installation: the trace of
    the position-1 installation entry. *)
val verify : expect_head:string option -> (Yojson.Basic.t, failure) result

(** A reviewed audit-store manifest with its pinned versions and checksums,
    separate from the application manifest. *)
type store

val store : Framework_migrate.Migration.manifest -> pins:(string * string) list -> store

(** [audit:install]: [guard] applies the caller's production guard
    ([--force]); [migration] resolves the migration login. [grant] is the
    raw [--grant] path. In production a bootstrap grant is required
    ([grant_required]): class [migration], operation [audit:install],
    [installation=-], the invocation's exact arguments, signed by the
    operator key in [FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE]; in development and
    test a grant is [grant_invalid]. The operator key is required in every
    environment and must differ from the audit key ([operator_key_reused]).
    Then the audit logins and the seed are checked, the pinned store is
    installed under its own ledger with the fixed grants, both key pins,
    the installation (this invocation's trace) and its environment in one
    transaction, which first requires database time within the grant's
    window ([grant_expired] with no effect otherwise), and the signed
    installation entry is appended at position 1 with the bootstrap grant's
    use in its own transaction. If that append fails the result is
    [audit_install_incomplete] (on a lost commit acknowledgement the entry
    "may not have been recorded"). A rerun resumes only an installation
    whose every pinned migration is recorded and whose head is at position
    0. [application] is the group's name and version. *)
val install : store -> guard:(unit -> (unit, failure) result) ->
  migration:(unit -> (Framework_db.Postgres.migration Framework_db.Postgres.Config.t, failure) result) ->
  application:string * string -> grant:string option -> (Yojson.Basic.t, failure) result

(** [audit:upgrade]: upgrade a store installed before operator grants. The
    same guard, environment, grant presence, configuration and operator key
    rules as [install], with a [migration] grant for [audit:upgrade] that
    names the existing installation. The store must exist
    ([audit_store_missing]) and its chain must verify; its position-1 trace
    and environment are the installation. A wrong installation is
    [grant_mismatch] with no effect, and so is another environment in
    production ([audit_unavailable] in development and test). The pending
    pinned audit-store migrations must be exactly [add_operator_grants]
    ([audit_store_unsupported]) and the head must already pin the audit key
    ([audit_upgrade_failed]). They are applied with the grants and the
    head's installation, environment and operator pin in one transaction,
    which first requires database time within the grant's window
    ([grant_expired] with no effect otherwise); then a signed v2
    [audit:upgrade] outcome entry is appended with the grant's use. Until
    that entry is recorded the store admits no other entry and no read. If
    the append fails the store stays upgraded and the result is
    [audit_upgrade_incomplete] ("may not have been recorded" on a lost
    commit acknowledgement); a rerun with a fresh grant then appends only
    the entry ([resumed]). With nothing pending and the entry recorded the
    result is [audit_store_current], unless the writer login fails the exact
    privilege check ([Framework_db.Postgres.Audit_adapter.writer_exact]), as
    on a store installed or upgraded before the writer needed every column it
    now reads: then, under the migration lock and within the grant's window
    by database time, the fixed grants are applied again on the migration
    login and a signed v2 [audit:upgrade] outcome entry is appended with the
    grant's use ([repaired], listing the recorded store migrations, none of
    them applied). Excess privileges are not revoked: the append then fails
    with [unsafe_database_role]. The grants stay applied when the entry is not
    recorded ([audit_upgrade_incomplete]); the store then admits work and a
    rerun is [audit_store_current]. *)
val upgrade : store -> guard:(unit -> (unit, failure) result) ->
  migration:(unit -> (Framework_db.Postgres.migration Framework_db.Postgres.Config.t, failure) result) ->
  application:string * string -> grant:string option -> (Yojson.Basic.t, failure) result

(** The invocation's argv after the command name, without the one [--grant]
    option and its value ([--grant FILE] or [--grant=FILE]), as a grant
    binds it; [None] unless [Sys.argv] names [operation] right after the
    executable. Only options before the first [--] are stripped: the
    separator and every later token, a [--grant] among them, are kept
    verbatim, since Cmdliner reads them as positional values. A second
    [--grant] before the separator, or one without a value, gives [None]
    (no grant matches). For the reviewed registries only. *)
val invocation_arguments : string -> string list option

(** [invocation_arguments] over an explicit argv (executable first). *)
val bound_arguments : string -> string array -> string list option

(** The grant file custody predicate on [lstat]/[fstat] metadata for the
    effective user [euid]: a regular file with one link, owned by [euid],
    not writable by group or others, at most [Framework_grant.max_bytes]. *)
val grant_file_admissible : euid:int -> Unix.stats -> bool

(** {1 The granted production gate}

    Spec Decision 10, steps 5–10, for a production invocation that the
    registry has already admitted (it decided the environment, refused a
    grant outside production, local-only commands, listeners and a write
    without [--force]). [grant] is the raw [--grant] path, [arguments] the
    registry-captured argv after the command name without [--grant] and its
    value, [grant_class] and [unattended] the compiled registration's.

    In order, before any database connection: no grant is [grant_required];
    the grant file's custody (a regular, unlinked file of at most 16 KiB
    owned by the invoking user and not group- or world-writable), the
    [FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE] custody, decoding and the
    signature (run after [before_verify], on a crypto runtime with no
    database checkout) are [grant_invalid]; the application, version,
    operation, class, a bound installation and the exact argv are
    [grant_mismatch]; the local window (60 seconds of skew on
    [not_before_ms] only) is [grant_expired]. Then the audit session is
    prepared ([audit_unavailable] without it) and the intent is appended
    with [Consume]: the store checks the head's operator pin
    ([grant_unavailable]), installation and environment
    ([grant_mismatch]), database time ([grant_expired]) and the use count
    ([grant_exhausted]) under the head lock, atomically with the use. Only
    then [run] runs; its outcome carries the grant ([Carry]). A read-class
    grant records effect kind [database_read], an [external] one
    [external_effect]. Every refusal goes through [fail] with fixed text,
    writes no entry and consumes no use. A use consumed with the intent is
    never given back, whatever [run] does. *)
val granted : ?before_verify:(unit -> unit) -> ?unattended:bool -> application:string * string ->
  operation:string -> grant_class:Framework_grant.grant_class -> grant:string option ->
  arguments:string list option -> last_failure:string option ref -> fail:(failure -> int) ->
  (unit -> int) -> int

(** [granted], whose [run] receives the unsigned part of the grant exactly as
    it was verified (its file is not read again). For a reviewed registry
    that bounds an external effect by the grant's own expiry. *)
val granted_with_grant : ?before_verify:(unit -> unit) -> ?unattended:bool -> application:string * string ->
  operation:string -> grant_class:Framework_grant.grant_class -> grant:string option ->
  arguments:string list option -> last_failure:string option ref -> fail:(failure -> int) ->
  (Framework_grant.unsigned -> int) -> int

(** [audit:verify] with its read grant (spec Decision 11 and Amendment 2).
    [grant] is the raw [--grant] path; in development and test a grant is
    [grant_invalid] and the chain is verified as by [verify]. In production
    a presented grant is first checked locally as by [granted] (class
    [read], operation [audit:verify], the exact argv). The head's identity
    is then read on the reader login: a head without an installation (a v1
    store awaiting [audit:upgrade]) is exempt and verified without binding
    any grant; a head with one needs a grant ([grant_required]) whose
    operator key pin is the head's ([grant_unavailable] otherwise) and
    whose installation is the head's in production ([grant_mismatch]). The
    grant is never consumed and nothing is appended. *)
val verify_granted : ?before_verify:(unit -> unit) -> application:string * string -> grant:string option ->
  expect_head:string option -> unit -> (Yojson.Basic.t, failure) result
