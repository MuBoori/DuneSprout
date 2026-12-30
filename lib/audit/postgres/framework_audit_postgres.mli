(** Privileged PostgreSQL store for the framework operator audit. Reviewed
    composition only; ordinary application code is refused by policy.

    The [framework_audit_writer] login has [INSERT] plus
    [SELECT (position, phase, trace, message_version, grant)] on [fw_audit_entry],
    [SELECT] plus [UPDATE (position, last_signature, last_time_ms)] on the
    single [fw_audit_head] row and [INSERT] plus [SELECT ("grant", position)]
    on [fw_operator_grant_use]. The [framework_audit_reader] login has
    [SELECT] on all three.

    Audit store v2 ([add_operator_grants]) adds the head's installation
    identity, installation environment and operator key pin, the per-entry
    message version and grant, and the use table. A store installed before
    it (v1) refuses every append with [Grant_unavailable] until
    [audit:upgrade], and so does an upgraded store until its [audit:upgrade]
    entry is recorded; it can still be read and verified. Every operation first checks on its own transaction
    that the session login is the expected one and holds exactly these
    privileges and nothing on any other public relation, so excess grants are
    refused. Both bindings require a private local socket. Signing and
    signature verification never run while a pool checkout is held. *)

(** [FRAMEWORK_AUDIT_WRITER_DATABASE_URL], login [framework_audit_writer]. *)
val writer_binding : Framework_db.Postgres.runtime Framework_db.Connection_binding.t

(** [FRAMEWORK_AUDIT_READER_DATABASE_URL], login [framework_audit_reader]. *)
val reader_binding : Framework_db.Postgres.runtime Framework_db.Connection_binding.t

(** Seed the head with a fixed capacity of 1 to 1,048,576 entries in the
    installation's own reviewed migration, after the framework
    [create_operator_audit] migration. Raises [Invalid_argument] outside the
    range. *)
val provision : capacity:int -> Framework_db.Schema.action

type error =
  | Full            (** The capacity is reached; nothing was written. *)
  | Busy            (** Three head conflicts; nothing was written. *)
  | Commit_unknown  (** The COMMIT outcome is unknown. Never retried. *)
  | Unsafe_role     (** Wrong login or excess privileges. *)
  | Corrupt         (** The stored head is inconsistent. *)
  | Key_mismatch    (** The signer is unpinned or its key pin differs from
                        the pin in the head; nothing was written. *)
  | Not_installed   (** The head is at position 0 and the draft is not the
                        installation entry; nothing was written. *)
  | Already_installed (** The draft names [audit:install] past position 0,
                          or [audit:upgrade] when the store is not an
                          upgraded store awaiting its upgrade entry;
                          nothing was written. *)
  | Unavailable     (** Database, configuration or signing failure. *)
  | Grant_unavailable (** A v1 store, a head without its operator pin or
                          installation, an upgraded store whose head entry
                          is still v1 (the upgrade entry is not recorded)
                          for any draft but [audit:upgrade], or a grant
                          whose operator key is not the pinned one;
                          nothing was written. *)
  | Grant_mismatch  (** The draft's environment is not the installation's,
                        the grant names another installation (or is a
                        bootstrap grant past position 0), the position-1
                        trace is not the installation, a grant is given
                        without its use bounds or the reverse, or a
                        carried grant has no intent with the draft's trace
                        that records the grant and its use, that intent's
                        grant is already carried by an outcome, or the
                        draft is an intent; nothing was written. *)
  | Grant_expired   (** Database time is before the grant's [not_before_ms]
                        or at or after its [expires_ms]; nothing was
                        written. *)
  | Grant_exhausted (** The grant's uses are all recorded; nothing was
                        written. *)

val error_code : error -> string

type writer
type reader

(** Bind a pool configured for the writer or reader login. No I/O. *)
val writer : Framework_db.Postgres.pool -> writer
val reader : Framework_db.Postgres.pool -> reader

type receipt = { position : int64; time_ms : int64 }

(** The use bounds of the grant the draft records ([Framework_audit.granted]),
    from the verified grant: its [uses], its window, the pin of the operator
    key that verified it ([Framework_grant.key_pin]) and its installation
    ([None] for a bootstrap grant). *)
type consume = { uses : int; not_before_ms : int64; expires_ms : int64; operator_pin : string;
                 installation : string option }

(** How a granted draft uses its grant. [Consume]: the draft records a new
    use of the grant (the intent of a granted invocation, or an entry that
    is the whole invocation such as the installation and upgrade entries).
    [Carry]: an outcome that carries the grant its own invocation's intent
    consumed; it records no use, and under the head lock it requires a
    recorded use of the same grant whose entry is an intent with the draft's
    trace and that grant in its own grant column, and no later outcome of
    that trace already carrying it (one outcome per granted intent). The window and use bound apply only to [Consume]; the pins,
    installation and environment checks apply to both. *)
type grant_use = Consume of consume | Carry of consume

(** Append one signed entry with a pinned signer
    ([Framework_audit.pinned_signer]). An unpinned signer, or a head whose
    [key_fingerprint] differs from the signer's pin or is unset, is
    [Key_mismatch] and writes nothing. A short read obtains the head, its pin,
    the database time and the login. The entry is signed outside the checkout
    and verified with the signer's public key. One transaction then locks the
    head, rechecks the pin, the login, the expected position and previous
    signature, that the signed time is at least the head's last time
    and not later than the database time, updates the head and inserts the
    entry. A conflict rereads and re-signs, at most three attempts in all.
    [Commit_unknown] is returned without a retry: reconcile by reading the
    entry at the expected position or with [verify].

    Position 1 is reserved for the installation entry: operation
    [audit:install], effect kind [Database_write], outcome [Succeeded] and
    exit status 0. At position 0 any other draft is [Not_installed], so an
    audited write between the installing commit and the installation entry
    takes no position. Past position 0 a draft naming [audit:install] is
    [Already_installed].

    Every entry is message v2. A store without the use table is
    [Grant_unavailable] before any other check. The short read and again the
    locked transaction check the head's operator pin, installation and
    installation environment against the draft and [use] (see the error
    constructors), and the upgrade gate: while an upgraded store's head
    entry is v1, only an [audit:upgrade] draft is admitted. With [Consume],
    the locked transaction also checks the window against database time and
    counts the grant's recorded uses under the head lock, then inserts the
    entry and the use row (the grant, its next ordinal and the entry's
    position) in the same transaction, so a use is recorded exactly when its
    entry commits. With [Carry], the locked transaction finds the intent use
    and inserts the entry only. *)
val append : ?use:grant_use -> writer -> Framework_audit.signer -> Framework_audit.draft ->
  (receipt, error) result

(** [append] for the one entry of an [audit:upgrade] that re-applied the
    fixed grants of a current store (see [repair]): the same checks, except
    that the draft must name [audit:upgrade] and the head entry must be v2.
    Another draft is [Grant_mismatch], a head entry that is still v1
    [Grant_unavailable] and position 0 [Not_installed]. *)
val append_repair : ?use:grant_use -> writer -> Framework_audit.signer -> Framework_audit.draft ->
  (receipt, error) result

(** The intent of that [audit:upgrade], appended before any privilege
    changes: [append_repair] for an intent draft that consumes its grant
    ([Consume]; no grant in development and test), on a writer transaction that requires only
    [Postgres.Audit_adapter.writer_bounded] (nothing beyond the exact set)
    instead of the exact check. The intent's own statements still need every
    writer privilege except [SELECT (phase, trace, "grant")] on
    [public.fw_audit_entry] and [SELECT (position)] on
    [public.fw_operator_grant_use], so only those gaps can be repaired. A
    writer with
    an excess privilege, or without [USAGE] on [public], is [Unsafe_role]; a
    statement that needs any other missing privilege fails as
    [Unavailable], and that store needs the writer grants applied again by
    hand on the migration login. The window, use count, pins and
    installation are checked as for [append], under the head lock, and the
    use row commits with the entry. Any other draft or use is
    [Grant_mismatch]. Every refusal writes nothing. *)
val append_repair_intent : ?use:grant_use -> writer -> Framework_audit.signer -> Framework_audit.draft ->
  (receipt, error) result

(** Whether the store admits ordinary work: [Ok ()] for an installed v2
    store whose upgrade, if any, is recorded; [Grant_unavailable] for a v1
    store or an upgraded store whose head entry is still v1. Reads the
    catalog and then, on the writer's own checked transaction, the head and
    the head entry's message version. Writes nothing. Other errors as
    [append]. *)
val admits : writer -> (unit, error) result

(** {1 Installation}

    Reviewed installation composition only ([audit:install]). *)

(** Before installation, check on their own transactions that the writer and
    reader logins pass the identity, membership, function and schema checks
    and hold no privilege on any relation in a non-system schema other than
    the audit tables. [Unsafe_role] otherwise. The generic runtime role check
    runs when each pool connects. *)
val ready_for_install : writer:Framework_db.Postgres.pool -> reader:Framework_db.Postgres.pool ->
  (unit, error) result

(** On the installing migration transaction: true when neither audit table
    exists. *)
val absent : Framework_db.Postgres.migration Framework_db.Postgres.session -> (bool, Framework_db.Error.t) result

(** A grant's validity window, epoch milliseconds: not before
    [not_before_ms], before [expires_ms]. *)
type window = { not_before_ms : int64; expires_ms : int64 }

(** [Outside_window]: database time ([clock_timestamp()]) on the caller's
    transaction is outside the grant's window. [Excess_privilege]: the
    writer role holds a privilege beyond the exact set ([repair] only).
    Every error requires the caller's transaction to roll back. *)
type finish_error = Outside_window | Excess_privilege | Database of Framework_db.Error.t

(** On the installing migration transaction, after the audit-store
    migrations: with a [window] (the bootstrap grant's), first require
    database time within it; then apply the fixed grants of
    [config/postgresql/audit-grants.sql] and set the head's
    [key_fingerprint] to [pin] (96 lowercase hex digits,
    [Framework_audit.key_pin]), [operator_key_fingerprint] to [operator_pin]
    ([Framework_grant.key_pin]; it must differ from [pin]), [installation]
    (32 lowercase hex digits: the trace of the installation entry to be
    appended at position 1) and [installation_environment], while the head
    is at position 0 and unpinned. Any other state fails and the caller's
    transaction must roll back. *)
val seal : ?window:window -> pin:string -> operator_pin:string -> installation:string ->
  environment:Framework_audit.environment ->
  Framework_db.Postgres.migration Framework_db.Postgres.session -> (unit, finish_error) result

(** On the upgrading migration transaction ([audit:upgrade]), after
    [add_operator_grants]: with a [window] (the migration grant's), first
    require database time within it; the head must already pin the audit
    key [pin] and hold no installation identity; position 1 must be the v1
    installation entry whose trace is [installation]. Then apply the fixed
    grants and record [installation], the environment of the position-1
    entry and [operator_pin]. Any other state fails and the caller's
    transaction must roll back. *)
val upgrade : ?window:window -> pin:string -> operator_pin:string -> installation:string ->
  Framework_db.Postgres.migration Framework_db.Postgres.session -> (unit, finish_error) result

(** On a migration transaction of [audit:upgrade] over a current store whose
    writer privileges fail the exact check (a store whose grants predate a
    privilege the checkout now requires), after [append_repair_intent]
    consumed the grant (its window is checked there): the head must already
    pin [pin], [operator_pin] and [installation], and the writer role must
    pass [Postgres.Audit_adapter.writer_bounded_named] before and after the
    fixed grants of [config/postgresql/audit-grants.sql] are applied again
    ([Excess_privilege] otherwise). Nothing else changes. Any error requires
    the caller's transaction to roll back. Excess privileges are never
    revoked. *)
val repair : pin:string -> operator_pin:string -> installation:string ->
  Framework_db.Postgres.migration Framework_db.Postgres.session -> (unit, finish_error) result

type head = { position : int64; capacity : int64; last_signature : string option; last_time_ms : int64 }

(** At most this many entries per page. *)
val max_page : int

(** The head's installation identity, installation environment and
    operator pin, from the same snapshot; all [None] in a v1 store. *)
type identity = { installation : string option; environment : string option; operator_pin : string option }

type page = { head : head; entries : Framework_audit.stored list; identity : identity }

(** The stored label of an environment. *)
val environment_label : Framework_audit.environment -> string

(** Entries after [after] in position order, at most [max_page], with the head
    from the same repeatable-read snapshot. Entries of a v1 store read as
    message version 1 without a grant. *)
val read : reader -> after:int64 -> (page, error) result

(** [installation] and [environment] are the trace and environment of the
    verified position-1 installation entry. [upgraded]: the head holds an
    installation identity (a v2 store). [head_version]: the message version
    of the head entry, so an upgraded store with [head_version = 1] awaits
    its [audit:upgrade] entry. *)
type verification = { verified : int64; head : head; installation : string; environment : string;
                      upgraded : bool; head_version : int }

type verify_error =
  | Store of error
  | Chain of Framework_audit.failure
  | Truncated of { head : int64; expected : int64 }
  | Install_missing  (** A valid position 1 that is not the installation
                         entry, or a head still at position 0. *)
  | Installation_mismatch (** The head's installation identity or
                              environment differs from the verified
                              position-1 entry, it lacks a well-formed
                              operator pin, or a head without an identity
                              ends in a v2 entry. *)
  | Grant_use_mismatch (** The unsigned use rows do not match the signed
                           entries: a granted intent without exactly one
                           use row of its grant at its position, a use row
                           at an entry that did not consume that grant,
                           ordinals that do not count 1, 2, ... per grant
                           in position order, an outcome whose grant is not
                           the grant of the newest intent of its trace, a
                           second outcome carrying one intent's grant, or a
                           use row at an outcome that follows an intent of
                           its trace. *)

(** Verify the whole chain in pages. Each page's transaction ends before its
    signatures are checked. Entries must name the writer login and signed
    times must not decrease. The head must name the last verified entry's
    position, signature and time. [expect_head] is an operator-retained head
    position; a lower stored head is [Truncated]. Without it, removal of the
    newest entries together with a matching head rewrite by the table owner is
    not detectable. A correctly signed position 1 that is not the
    installation entry is [Install_missing], and so is a store whose head
    is still at position 0 (installed without its installation entry).
    The head's installation identity and environment must equal the
    position-1 entry's trace and environment ([Installation_mismatch]); the
    operator pin is checked only for presence and form, since the chain
    does not record the operator key. In a store with operator grants the
    use rows up to the verified head are then read in pages on the reader's
    own checked transactions and cross-checked with the signed entries
    ([Grant_use_mismatch]).
    [before_verify] is passed to
    [Framework_audit.verify_page]. *)
val verify : ?expect_head:int64 -> ?before_verify:(unit -> unit) -> reader -> Framework_crypto.runtime ->
  Framework_audit.key Framework_crypto.Signing.public_key -> (verification, verify_error) result
