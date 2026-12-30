type effect_kind = Offline_read | Database_read | Database_write | Workspace_write | Listener | External_effect
type variant = No_variant | Pretend_database_read
type locking = Unspecified | Submission_observation | Event_observation
type metadata = private {
  name : string;
  effect_kind : effect_kind;
  json_output : bool;
  locking : locking;
  variant : variant;
}
type context
type t
type error = Invalid_command_registry
(** Register a command whose term runs while Cmdliner evaluates it, before
    any gate. A group with a [gate] refuses a [Database_read] or
    [Database_write] command built here ([Invalid_command_registry]): those
    come from [make_read] and [make_write]. An [External_effect] is always
    refused here: it comes from [make_external] or [make_external_process]. [exits] is the EXIT STATUS
    section of the command's help (default: Cmdliner's own list); it changes
    only that text. *)
val make : ?locking:locking -> ?exits:Cmdliner.Cmd.Exit.info list -> name:string -> doc:string -> effect_kind:effect_kind -> json_output:bool ->
  variant:variant -> (context -> int) Cmdliner.Term.t -> (t, error) result

(** Lift an already evaluated command: its effect runs while Cmdliner
    evaluates the term, before any gate. *)
val lift : int Cmdliner.Term.t -> (context -> int) Cmdliner.Term.t

(** How a [Database_read] command is admitted. The registry decides it after
    Cmdliner parses the invocation, from the selector and [FRAMEWORK_ENV].

    - [Plain_read]: a read-class invocation in every environment.
    - [Local_read refusal]: a read that runs only in development or test. In
      production (an unset [FRAMEWORK_ENV] is production) the registry
      refuses before the body runs with [production_guard] (exit 3) and the
      [refusal] message; an invalid [FRAMEWORK_ENV] is refused with
      [invalid_environment] (exit 2). It adds no flag and needs a group
      [gate]. *)
type read_selector = Plain_read | Local_read of string

(** Register a [Database_read] command. Its body is a thunk that runs only
    after the gate admits it. [json] is the command's own [--json] term
    (also passed to the body).

    Cmdliner evaluates the term that builds the thunk while it parses, so
    building the thunk must have no effect (reviewed source, not a type
    guarantee): a staged term such as
    [Term.(const (fun json -> let r = list json in fun () -> r) $ json)]
    runs [list] before any gate. *)
val make_read : ?locking:locking -> name:string -> doc:string -> json:bool Cmdliner.Term.t -> scope:read_selector ->
  (unit -> int) Cmdliner.Term.t -> (t, error) result

(** How a [Database_write] command's audit scope is decided. The registry
    builds the scope itself, after Cmdliner parses the invocation, from the
    selector, its own [--force] and [--pretend] terms and [FRAMEWORK_ENV],
    and passes the same parsed [force] and [pretend] to the body: no scope
    value exists for other code to build, pre-evaluate or substitute.

    - [Forced] and [Migration]: a mutation, production permitted by
      [--force]. The registry adds [--force].
    - [Previewed] and [Migration_previewed]: a mutation unless [--pretend],
      production permitted by [--force]. The registry adds [--force] and
      [--pretend] and declares the [--pretend] [database_read] variant.
    - [Local_only refusal]: a mutation that runs only in development or test.
      In production (an unset [FRAMEWORK_ENV] is production) the registry
      refuses before the body runs, unaudited, with [production_guard]
      (exit 3) and the [refusal] message, and an invalid [FRAMEWORK_ENV]
      with [invalid_environment] (exit 2). The registry adds no flag; the
      body receives [force = false] and [pretend = false].

    Audited: a mutation in development or test, or a permitted mutation in
    production. A [--pretend] dry run is a read-class invocation. Not
    audited: a production mutation that the command's own guard refuses,
    and, for the other selectors, an invalid [FRAMEWORK_ENV], which every
    write command refuses with [invalid_environment] before any effect. The
    migration selectors currently decide the same scope as [Forced] and
    [Previewed]. The body must honour the [force] and [pretend] it receives
    (reviewed source). *)
type selector = Forced | Previewed | Local_only of string | Migration | Migration_previewed

(** The registry's own [--force] and [--pretend] flags, with their help
    text. *)
type flags
val flags : force:string -> pretend:string -> flags

(** Register a [Database_write] command. Its body is a thunk applied to the
    parsed [force] and [pretend] after the gate admits it: nothing runs while
    Cmdliner parses. A [Local_only] write needs a group [gate]. [unattended]
    (default [false]) declares the operation unattended (spec Decision 5):
    with a granted gate its production grant, not a [--pretend] preview's,
    is checked against the unattended bounds (at most 1440 uses within 24
    hours). Only the compiled registration sets it. *)
val make_write : ?unattended:bool -> name:string -> doc:string -> flags:flags -> json:bool Cmdliner.Term.t -> scope:selector ->
  (force:bool -> pretend:bool -> int) Cmdliner.Term.t -> (t, error) result

(** Register [audit:install], a [Database_write] command that never passes
    the audit gate because it creates the audit store the gate needs. The
    name is fixed. The body receives the group's application name and
    version, applies its own production guard ([--force]) and checks its own
    bootstrap grant. *)
val make_audit_install : doc:string -> json:bool Cmdliner.Term.t -> (string * string -> int) Cmdliner.Term.t ->
  (t, error) result

(** Register [audit:upgrade], the other ungated [Database_write]: a store
    that predates operator grants refuses every audited append until it is
    upgraded. The name is fixed. The body applies its own production guard
    and checks its own migration grant. *)
val make_audit_upgrade : doc:string -> json:bool Cmdliner.Term.t -> (string * string -> int) Cmdliner.Term.t ->
  (t, error) result

(** Register [audit:verify], a [Database_read] whose body checks its own
    read grant ([Framework_audit_command.verify_granted]): it appends
    nothing, consumes nothing and is exempt on a store without an
    installation identity. The name is fixed. *)
val make_audit_verify : doc:string -> json:bool Cmdliner.Term.t -> (string * string -> int) Cmdliner.Term.t ->
  (t, error) result

(** Register a [Listener] whose body is a thunk. The registry runs it only
    in development or test: in production (an unset [FRAMEWORK_ENV] is
    production) it prints [Production listener disabled] (exit 3) and under
    an invalid [FRAMEWORK_ENV] [Invalid environment] (exit 2) before the
    body, so no binding is read and no session opens. With a granted gate
    the command also takes the registry's [--grant], which is refused in
    development and test ([grant_invalid], exit 3) and never admits a
    listener in production. *)
val make_listener : name:string -> doc:string -> (unit -> int) Cmdliner.Term.t -> (t, error) result

(** The EXIT STATUS section of a command with these codes, and those that
    Cmdliner itself returns for a parse or internal error. *)
val exits : (int * string) list -> Cmdliner.Cmd.Exit.info list

(** The endpoints an external command declares (outbound-01, D7 and S3) and
    how a selection becomes the scope its body receives. [endpoints] lists the
    declared [(name, class)] pairs in ascending name order, class [external]
    or [internal]. [select] refuses ([None]) a name that is not declared with
    that class; otherwise it gives the scope constructor: applied to the
    verified grant in production and to [None] in development and test. The
    registry knows no scope type of its own, so a registry that links no scope
    constructor (framework-scheduler) can build no outbound scope. *)
type 'scope external_endpoints = {
  endpoints : (string * string) list;
  select : external_:string list -> internal:string list -> (Framework_grant.unsigned option -> 'scope) option;
}

(** Register an [External_effect] command. The registry adds [--force] and
    the repeatable [--outbound NAME] and [--outbound-internal NAME] (at most
    16 each), the only source of the selection: the grant binds the exact
    argv, so it fixes the endpoints. Before any gate, a selection that is
    empty, too long or refused by [select] is a usage error: the line
    [NAME: invalid_outbound_selection] on standard error (exit 2). Then an
    invalid [FRAMEWORK_ENV] is [invalid_environment] (exit 2), and production
    without [--force] is [production_guard] (exit 3) with or without a grant,
    which is not read. Production with [--force] needs an [external] grant,
    single use and at most 15 minutes. The body is a function of the scope and
    runs only after the gate admits it. The command needs a group with a
    [granted] gate. Refused ([Invalid_command_registry]): no endpoint or more
    than 64, names not in strictly ascending order, or another class. [exits]
    is as for [make]. *)
val make_external : ?exits:Cmdliner.Cmd.Exit.info list -> name:string -> doc:string -> json:bool Cmdliner.Term.t -> endpoints:'scope external_endpoints ->
  ('scope -> int) Cmdliner.Term.t -> (t, error) result

(** The programs a command declares (outbound-02 Task 6; P8) and how a selection
    becomes the scope its body receives. [programs] lists each declared name
    with its compiled entry for [capabilities --json]
    ([Framework_process.Registry.manifest]), in ascending name order. [select]
    refuses ([None]) a name that is not declared; otherwise it gives the scope
    constructor, as for {!external_endpoints}. *)
type 'scope external_programs = {
  programs : (string * Yojson.Basic.t) list;
  select : string list -> (Framework_grant.unsigned option -> 'scope) option;
}

(** Register an [External_effect] command that starts declared programs. It is
    {!make_external} with the repeatable [--program NAME] (1 to 16 in one
    invocation) as the only source of the selection, and the line
    [NAME: invalid_process_selection] on standard error (exit 2) for a refused
    one, before any gate and without reading a grant. Refused
    ([Invalid_command_registry]): no program or more than 64, or names not in
    strictly ascending order. *)
val make_external_process : ?exits:Cmdliner.Cmd.Exit.info list -> name:string -> doc:string -> json:bool Cmdliner.Term.t ->
  programs:'scope external_programs -> ('scope -> int) Cmdliner.Term.t -> (t, error) result

(** What the registry decided for one parsed invocation, before any effect.
    [Run None] runs a write body unaudited, [Run (Some environment)] audited
    in that environment. [Read] is a read-class invocation: a [make_read]
    command or a [--pretend] preview. [Refuse_production refusal] is a
    [Local_only] write or [Local_read] read in production: the gate renders
    [production_guard] (exit 3) with [refusal] and never runs the body.
    [Invalid_environment] is a local-only command under an invalid
    [FRAMEWORK_ENV] (with a granted gate, every gated read and write under
    one): the gate renders [invalid_environment] (exit 2) and never runs
    the body. *)
type admission =
  | Run of Framework_audit.environment option
  | Read
  | Refuse_production of string
  | Invalid_environment

(** Runs a [make_read] or [make_write] command body after its arguments are
    parsed. *)
type gate = context -> name:string -> json:bool -> admission -> (unit -> int) -> int

(** The class of authority the registry declares for one invocation: a
    [make_read] read and every [--pretend] preview is [Read_grant], a
    [Forced] or [Previewed] write [Write_grant], a migration selector
    [Migration_grant], a [make_external] or [make_external_process] command
    [External_grant]. *)
type grant_class = Read_grant | Write_grant | Migration_grant | External_grant

(** What a registry with a granted gate decided for one parsed invocation
    (spec Decision 10, steps 2–4), before any effect.
    - [Admit admission]: no grant is involved. Development and test without
      [--grant] (the [admission] the selector decided), a local-only
      command in production ([Refuse_production], with or without a grant),
      a production write without [--force] ([Run None]: the body's own
      guard refuses it with [production_guard], and a grant is not read),
      [Admit Invalid_environment] for every read and write under an invalid
      [FRAMEWORK_ENV] (with or without a grant), and the audit store
      commands, which check their own grants.
    - [Grant_outside_production]: [--grant] in development or test; the
      gate renders [grant_invalid] and never runs the body.
    - [Granted]: a production database invocation. [grant] is the raw
      [--grant] path; [arguments] the argv after the command name without
      [--grant] and its value
      ({!Framework_audit_command.invocation_arguments}: nothing after [--]
      is stripped), read by the registry after Cmdliner matched the
      command; [grant_class] and [unattended] come only from the production
      admission the registration declares for this invocation (the row
      [capabilities --json] prints, the [--pretend] variant's for a
      preview), never from argv, configuration or the grant. A production
      database invocation whose declaration grants no class is
      [Admit (Refuse_production _)]. *)
type request =
  | Admit of admission
  | Grant_outside_production
  | Granted of { grant_class : grant_class; unattended : bool; grant : string option;
                 arguments : string list option }

(** Runs a gated body. It passes [Some unsigned], the grant it verified and
    consumed, for a [Granted] request and [None] for an admitted one; only an
    external command's scope uses it. *)
type granted_gate = context -> name:string -> json:bool -> request ->
  (Framework_grant.unsigned option -> int) -> int

(** With [gate], every [Database_read] and [Database_write] command must come
    from [make_read] or [make_write] (otherwise [Invalid_command_registry],
    the rule of [Framework_audit_command.ungated_effect_permitted]) and runs
    through the gate. Without [gate], a [Local_only] write or [Local_read]
    read is refused ([Invalid_command_registry]). With [granted] instead of
    [gate], every [make_read] and [make_write] command also takes the
    registry's own [--grant] option and the gate receives a [request]; a
    [Listener] must come from [make_listener]. Without [granted], an
    [External_effect] command is refused. Passing both [gate] and
    [granted] is [Invalid_command_registry]. *)
val group : ?doc:string -> ?gate:gate -> ?granted:granted_gate -> name:string -> version:string -> t list ->
  (int Cmdliner.Cmd.t, error) result
val application : context -> string * string
val commands : context -> metadata list

(** The [capabilities --json] rows of a group with a [granted] gate (spec
    Decisions 4 and 14), one per registered command in bytewise name order,
    from what its constructor declared: [make] offline reads and workspace
    writes need no grant; [make_read] a read grant ([Local_read] is refused);
    [make_write] a write or migration grant with [--force], unattended when
    the registration says so, and a [--pretend] variant a read grant
    ([Local_only] is refused); [audit:install] a bootstrap grant;
    [audit:upgrade] a migration grant; [audit:verify] a read grant that
    appends nothing; a listener is refused; [make_external] an [external]
    grant with [--force], and its row lists the declared endpoints;
    [make_external_process] the same, with the declared programs. Computed from the compiled
    registry alone: no configuration, file, environment or database is
    read. A group without a granted gate is [Invalid_command_registry]. *)
val capabilities : context -> ((string * Yojson.Basic.t) list, error) result
