open Cmdliner

type effect_kind = Offline_read | Database_read | Database_write | Workspace_write | Listener | External_effect
type variant = No_variant | Pretend_database_read

type locking = Unspecified | Submission_observation | Event_observation
type metadata = {
  name : string;
  effect_kind : effect_kind;
  json_output : bool;
  locking : locking;
  variant : variant;
}

type selector = Forced | Previewed | Local_only of string | Migration | Migration_previewed
type flags = { force : bool Term.t; pretend : bool Term.t }
type read_selector = Plain_read | Local_read of string
type admission =
  | Run of Framework_audit.environment option
  | Read
  | Refuse_production of string
  | Invalid_environment

type grant_class = Read_grant | Write_grant | Migration_grant | External_grant
type request =
  | Admit of admission
  | Grant_outside_production
  | Granted of { grant_class : grant_class; unattended : bool; grant : string option;
                 arguments : string list option }

module X = Framework_audit_command

(* What a registration declares for production: its own admission and, for
   a [--pretend] variant, the variant's (spec Decision 4). Only the
   constructors below build it. *)
type capability = { production : X.admission; pretend : X.admission option }

(* What a body receives from the gate that runs it: the verified grant of a
   granted production invocation, nothing otherwise. *)
type body = Framework_grant.unsigned option -> int

(* What the scope of a command with an external effect can name. *)
type declared =
  | Nothing
  | Endpoints of (string * string) list      (* names and classes *)
  | Programs of (string * Yojson.Basic.t) list  (* names and compiled entries *)

type context = {
  application : string * string;
  commands : metadata list;
  capabilities : (metadata * capability * declared) list;
  gate : gate option;
  granted : granted_gate option;
}
and gate = context -> name:string -> json:bool -> admission -> (unit -> int) -> int
and granted_gate = context -> name:string -> json:bool -> request -> body -> int

(* [term ~granted] is built by [group]: with a granted gate the registry
   adds its own --grant option to every gated command. *)
type t = {
  metadata : metadata;
  capability : capability;
  doc : string;
  exits : Cmd.Exit.info list;  (* the EXIT STATUS section of the command's help *)
  gated : bool;
  local_only : bool;
  listener : bool;
  declared : declared;
  term : granted:bool -> (context -> int) Term.t;
}

type error = Invalid_command_registry

let valid_name name =
  let length = String.length name in
  let rec start index =
    index < length && match name.[index] with
    | 'a' .. 'z' -> rest (index + 1)
    | _ -> false
  and rest index =
    index = length || match name.[index] with
    | 'a' .. 'z' | '0' .. '9' | '_' -> rest (index + 1)
    | '-' | ':' -> start (index + 1)
    | _ -> false
  in
  length > 0 && length <= 64 && start 0

let valid_version version =
  let length = String.length version in
  length > 0 && length <= 64 &&
  String.for_all (function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '.' | '+' | '_' | '-' -> true
    | _ -> false) version

let make ?(locking = Unspecified) ?(exits = Cmd.Exit.defaults) ~name ~doc ~effect_kind ~json_output ~variant term =
  if not (valid_name name) || (locking <> Unspecified && effect_kind <> Database_read) ||
     (variant = Pretend_database_read && effect_kind <> Database_write) ||
     effect_kind = External_effect (* only [make_external] and [make_external_process] *)
  then Error Invalid_command_registry
  else
    (* An ungated database command is refused by every gated group; a
       listener outside [make_listener] by every granted group. *)
    let production = match effect_kind with
      | Offline_read | Workspace_write -> X.Admitted
      | Listener | Database_read | Database_write | External_effect -> X.Refused in
    Ok { metadata = { name; effect_kind; json_output; locking; variant };
         capability = { production; pretend = None }; doc; exits; gated = false; local_only = false;
         listener = false; declared = Nothing; term = (fun ~granted:_ -> term) }

let lift term = Term.(const (fun code _context -> code) $ term)

let flags ~force ~pretend =
  { force = Arg.(value & flag & info ["force"] ~doc:force);
    pretend = Arg.(value & flag & info ["pretend"] ~doc:pretend) }

(* The scope is decided here, from the registry's own parsed terms, and the
   body receives the same [force] and [pretend]: the scope and the body's
   guard read one value. *)
let audited ~mutation ~production = Run (Framework_audit_command.scope ~mutation ~production)

(* A local-only command runs only in development or test. The registry
   refuses production and an invalid FRAMEWORK_ENV before the body. *)
let local_admission ~admitted refusal = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some "development" -> admitted Framework_audit.Development
  | Some "test" -> admitted Framework_audit.Test
  | Some "production" | None -> Refuse_production refusal
  | Some _ -> Invalid_environment

let audited_locally environment = Run (Some environment)
let read_locally (_ : Framework_audit.environment) = Read

(* A --pretend preview is a read-class invocation. *)
let parsed flags = function
  | Forced | Migration ->
      Term.(const (fun force -> audited ~mutation:true ~production:force, force, false) $ flags.force)
  | Previewed | Migration_previewed ->
      Term.(const (fun pretend force ->
          (if pretend then Read else audited ~mutation:true ~production:force), force, pretend)
            $ flags.pretend $ flags.force)
  | Local_only refusal ->
      Term.(const (fun () -> local_admission ~admitted:audited_locally refusal, false, false) $ const ())

(* Without a gate the body runs directly; [group] refuses a local-only
   command without a gate, so the refusals below are not reached. *)
let run_ungated ~name admission body = match admission with
  | Run _ | Read -> body ()
  | Refuse_production refusal -> prerr_endline (name ^ ": " ^ refusal); 3
  | Invalid_environment -> prerr_endline (name ^ ": Invalid framework environment"); 2

(* The registry's own --grant. Its value is a path the gate reads; the file
   never grants anything by its location. *)
let grant_term = Arg.(value & opt (some string) None & info ["grant"] ~docv:"FILE"
  ~doc:"Operator grant file for this exact production invocation (framework.grant.v1). Refused in development and test.")

(* The production admission this invocation's registration declares in its
   capability row, which [capabilities --json] prints: the variant's for a
   --pretend preview, the command's otherwise. The gate's class and
   unattended flag come from it, so the gate and the row cannot differ. A
   declaration that grants no class refuses the invocation. *)
let declared_grant = function
  | Some (X.Granted {grant_class = Framework_grant.Read; unattended; _}) -> Some (Read_grant, unattended)
  | Some (X.Granted {grant_class = Framework_grant.Write; unattended; _}) -> Some (Write_grant, unattended)
  | Some (X.Granted {grant_class = Framework_grant.Migration; unattended; _}) -> Some (Migration_grant, unattended)
  | Some (X.Granted {grant_class = Framework_grant.External; unattended; _}) -> Some (External_grant, unattended)
  | Some (X.Admitted | X.Bootstrap | X.Refused)
  | None -> None

(* Spec Decision 10, steps 2-4, from FRAMEWORK_ENV, the decision [admission]
   the selector made and the declared production admission of this
   invocation. The argv the grant binds is captured here, in the registry,
   after Cmdliner matched [name]. *)
let request ~name ~declared admission grant =
  match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") ->
      if Option.is_some grant then Grant_outside_production else Admit admission
  | Some "production" | None -> begin
      match admission, declared_grant declared with
      | (Refuse_production _ | Invalid_environment | Run None), (None | Some _) -> Admit admission
      | (Run (Some _) | Read), None -> Admit (Refuse_production "Production use is not declared for this command")
      | (Run (Some _) | Read), Some (grant_class, unattended) ->
          Granted {grant_class; unattended; grant;
                   arguments = Framework_audit_command.invocation_arguments name}
    end
  (* An invalid value is refused here for every gated read and write, with
     or without a grant: no read gate or body decides it. *)
  | Some _ -> begin
      match admission with
      | Run _ | Read | Invalid_environment -> Admit Invalid_environment
      | Refuse_production _ -> Admit admission
    end

(* With a granted gate, the decision goes through [request]; otherwise the
   plain gate (or none) receives the admission. *)
let dispatch ~name ~json ~declared admission grant (body : body) context =
  match context.granted, context.gate with
  | Some granted, _ ->
      granted context ~name ~json (request ~name ~declared admission grant) body
  | None, Some gate -> gate context ~name ~json admission (fun () -> body None)
  | None, None -> run_ungated ~name admission (fun () -> body None)

let with_grant ~granted term =
  if granted then Term.(const (fun run grant -> run grant) $ term $ grant_term)
  else Term.(const (fun run -> run None) $ term)

(* A read grant, never with --force; an audited read appends its intent and
   outcome. *)
let read_grant ~audited = X.Granted {grant_class = Framework_grant.Read; force = false; audited; unattended = false}

let make_read ?(locking = Unspecified) ~name ~doc ~json ~scope term =
  if not (valid_name name) then Error Invalid_command_registry
  else
    let metadata = { name; effect_kind = Database_read; json_output = true; locking; variant = No_variant } in
    let admission, local_only = match scope with
      | Plain_read -> Term.(const (fun () -> Read) $ const ()), false
      | Local_read refusal ->
          Term.(const (fun () -> local_admission ~admitted:read_locally refusal) $ const ()), true in
    let production = match scope with
      | Plain_read -> read_grant ~audited:true
      | Local_read _ -> X.Refused in
    let run json admission body grant context =
      let body _ = body () in
      dispatch ~name ~json ~declared:(Some production) admission grant body context in
    Ok { metadata; capability = { production; pretend = None }; doc; exits = Cmd.Exit.defaults; gated = true; local_only; listener = false; declared = Nothing;
         term = (fun ~granted -> with_grant ~granted Term.(const run $ json $ admission $ term)) }

let make_write ?(unattended = false) ~name ~doc ~flags ~json ~scope term =
  if not (valid_name name) then Error Invalid_command_registry
  else
    let variant, local_only = match scope with
      | Previewed | Migration_previewed -> Pretend_database_read, false
      | Forced | Migration -> No_variant, false
      | Local_only _ -> No_variant, true in
    let metadata = { name; effect_kind = Database_write; json_output = true; locking = Unspecified; variant } in
    let mutation grant_class = X.Granted {grant_class; force = true; audited = true; unattended} in
    let capability = match scope with
      | Forced -> { production = mutation Framework_grant.Write; pretend = None }
      | Migration -> { production = mutation Framework_grant.Migration; pretend = None }
      | Previewed -> { production = mutation Framework_grant.Write; pretend = Some (read_grant ~audited:true) }
      | Migration_previewed ->
          { production = mutation Framework_grant.Migration; pretend = Some (read_grant ~audited:true) }
      | Local_only _ -> { production = X.Refused; pretend = None } in
    let run json (admission, force, pretend) body grant context =
      let body _ = body ~force ~pretend in
      (* The class and unattended flag come from the declared capability
         only; a preview's read grant is never unattended. *)
      let declared = if pretend then capability.pretend else Some capability.production in
      dispatch ~name ~json ~declared admission grant body context in
    Ok { metadata; capability; doc; exits = Cmd.Exit.defaults; gated = true; local_only; listener = false; declared = Nothing;
         term = (fun ~granted -> with_grant ~granted Term.(const run $ json $ parsed flags scope $ term)) }

type 'scope external_endpoints = {
  endpoints : (string * string) list;
  select : external_:string list -> internal:string list -> (Framework_grant.unsigned option -> 'scope) option;
}

type 'scope external_programs = {
  programs : (string * Yojson.Basic.t) list;
  select : string list -> (Framework_grant.unsigned option -> 'scope) option;
}

(* An EXIT STATUS section with the codes of docs/discovery.md. Cmdliner itself
   returns only 124 and 125 for these commands. *)
let exits own =
  let module Exit = Cmdliner.Cmd.Exit in
  List.map (fun (code, doc) -> Exit.info code ~doc) own
  @ List.filter (fun info -> List.mem (Exit.info_code info) Exit.[cli_error; internal_error]) Exit.defaults

let most_declared = 64
let most_selected = 16

(* An external effect runs in development and test, and in production only
   with --force, which the registry itself requires: the body has no guard of
   its own. *)
let external_admission ~force = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some "production" | None when force -> Run (Some Framework_audit.Production)
  | Some _ | None -> local_admission ~admitted:audited_locally "Production external effects require --force"

(* Both kinds of external command. [selection] gives the scope constructor, or
   [None] for a selection that is refused before any gate, with the line
   [refusal]. *)
let external_command ~exits ~name ~doc ~json ~names ~declared ~selection ~refusal term =
  let rec ascending = function
    | a :: (b :: _ as rest) -> String.compare a b < 0 && ascending rest
    | [] | [_] -> true in
  if not (valid_name name) || names = [] || List.length names > most_declared || not (ascending names)
  then Error Invalid_command_registry
  else
    let metadata = { name; effect_kind = External_effect; json_output = true; locking = Unspecified;
                     variant = No_variant } in
    let production = X.Granted {grant_class = Framework_grant.External; force = true; audited = true;
                                unattended = false} in
    let run json force scope body grant context =
      match scope with
      | None -> prerr_endline (name ^ ": " ^ refusal); 2
      | Some scope ->
          dispatch ~name ~json ~declared:(Some production) (external_admission ~force) grant
            (fun unsigned -> body (scope unsigned)) context in
    let force = Arg.(value & flag & info ["force"]
      ~doc:"Permit the external effect in production, which also needs a grant. This flag grants no operator authority.") in
    Ok { metadata; capability = { production; pretend = None }; doc; exits; gated = true; local_only = false; listener = false;
         declared;
         term = (fun ~granted -> with_grant ~granted Term.(const run $ json $ force $ selection $ term)) }

let selected_names option ~docv ~doc = Arg.(value & opt_all string [] & info [option] ~docv ~doc)
let bounded names = List.length names <= most_selected

let make_external ?(exits = Cmd.Exit.defaults) ~name ~doc ~json ~endpoints:{ endpoints; select } term =
  let selection external_ internal =
    if (external_ = [] && internal = []) || not (bounded external_ && bounded internal) then None
    else select ~external_ ~internal in
  let selection = Term.(const selection
    $ selected_names "outbound" ~docv:"ENDPOINT" ~doc:"Declared external endpoint this run may call. Repeatable."
    $ selected_names "outbound-internal" ~docv:"ENDPOINT"
        ~doc:"Declared internal endpoint this run may call. Repeatable.") in
  if not (List.for_all (fun (_, cls) -> cls = "external" || cls = "internal") endpoints)
  then Error Invalid_command_registry
  else external_command ~exits ~name ~doc ~json ~names:(List.map fst endpoints) ~declared:(Endpoints endpoints)
         ~selection ~refusal:"invalid_outbound_selection" term

let make_external_process ?(exits = Cmd.Exit.defaults) ~name ~doc ~json ~programs:{ programs; select } term =
  let selection names = if names = [] || not (bounded names) then None else select names in
  let selection = Term.(const selection
    $ selected_names "program" ~docv:"PROGRAM" ~doc:"Declared program this run may start. Repeatable.") in
  external_command ~exits ~name ~doc ~json ~names:(List.map fst programs) ~declared:(Programs programs)
    ~selection ~refusal:"invalid_process_selection" term

(* The two writes that cannot pass the audit gate: one creates the audit
   store and the other upgrades a store that predates operator grants, which
   refuses every audited append until it is upgraded. Each checks its own
   operator grant and records its own entry. Their names are fixed, so no
   other command can take this route past the gate. *)
let make_audit_store ~name ~effect_kind ~doc ~json term =
  let production = match name with
    | "audit:install" -> X.Bootstrap
    | "audit:upgrade" -> X.Granted {grant_class = Framework_grant.Migration; force = true; audited = true;
                                    unattended = false}
    (* audit:verify checks a read grant but appends nothing. *)
    | "audit:verify" -> read_grant ~audited:false
    | _ -> invalid_arg "make_audit_store" in
  let metadata = { name; effect_kind; json_output = true; locking = Unspecified; variant = No_variant } in
  let run json body context =
    let body () = body context.application in
    match context.granted, context.gate with
    | Some granted, _ -> granted context ~name ~json (Admit (Run None)) (fun _ -> body ())
    | None, Some gate -> gate context ~name ~json (Run None) body
    | None, None -> body () in
  Ok { metadata; capability = { production; pretend = None }; doc; exits = Cmd.Exit.defaults; gated = true; local_only = false;
       listener = false; declared = Nothing; term = (fun ~granted:_ -> Term.(const run $ json $ term)) }

let make_audit_install ~doc ~json term =
  make_audit_store ~name:"audit:install" ~effect_kind:Database_write ~doc ~json term
let make_audit_upgrade ~doc ~json term =
  make_audit_store ~name:"audit:upgrade" ~effect_kind:Database_write ~doc ~json term
let make_audit_verify ~doc ~json term =
  make_audit_store ~name:"audit:verify" ~effect_kind:Database_read ~doc ~json term

(* A listener runs only in development or test. The registry refuses
   production and an invalid FRAMEWORK_ENV before the body runs, with the
   fixed lines the listener itself prints, so no binding is read and no
   session opens. With a granted gate it takes the registry's --grant, which
   is refused in development and test and never admits a listener. *)
let make_listener ~name ~doc term =
  if not (valid_name name) then Error Invalid_command_registry
  else
    let metadata = { name; effect_kind = Listener; json_output = false; locking = Unspecified;
                     variant = No_variant } in
    let run body grant (_ : context) = match Sys.getenv_opt "FRAMEWORK_ENV" with
      | Some ("development" | "test") when Option.is_some grant ->
          prerr_endline "grant_invalid: Grants apply only in production"; 3
      | Some ("development" | "test") -> body ()
      | Some "production" | None -> prerr_endline "Production listener disabled"; 3
      | Some _ -> prerr_endline "Invalid environment"; 2 in
    Ok { metadata; capability = { production = X.Refused; pretend = None }; doc; exits = Cmd.Exit.defaults; gated = true;
         local_only = false; listener = true; declared = Nothing; term = (fun ~granted -> with_grant ~granted Term.(const run $ term)) }

let effect_label = function
  | Offline_read -> "offline_read"
  | Database_read -> "database_read"
  | Database_write -> "database_write"
  | Workspace_write -> "workspace_write"
  | Listener -> "listener"
  | External_effect -> "external_effect"

let group ?doc ?gate ?granted ~name ~version descriptors =
  let count = List.length descriptors in
  (* The rule shared with the generated applications: a database read or
     write must be a gated thunk. *)
  let ungated descriptor = not (descriptor.gated ||
    Framework_audit_command.ungated_effect_permitted (effect_label descriptor.metadata.effect_kind)) in
  (* A granted registry also refuses a listener that does not come from
     [make_listener]: its production refusal must be the registry's. *)
  let ungated_listener descriptor = descriptor.metadata.effect_kind = Listener && not descriptor.listener in
  (* Only a granted gate can hand a body the grant that bounds its scope. *)
  let external_ descriptor = descriptor.metadata.effect_kind = External_effect in
  let gated = Option.is_some gate || Option.is_some granted in
  if count = 0 || count > 128 || not (valid_name name) || not (valid_version version) ||
     (Option.is_some gate && Option.is_some granted) ||
     (gated && List.exists ungated descriptors) ||
     (Option.is_some granted && List.exists ungated_listener descriptors) ||
     (Option.is_none granted && List.exists external_ descriptors) ||
     (not gated && List.exists (fun descriptor -> descriptor.local_only) descriptors)
  then Error Invalid_command_registry
  else
    let capabilities =
      List.map (fun descriptor -> descriptor.metadata, descriptor.capability, descriptor.declared) descriptors
      |> List.sort (fun (a, _, _) (b, _, _) -> String.compare a.name b.name) in
    let commands = List.map (fun (metadata, _, _) -> metadata) capabilities in
    let rec distinct = function
      | first :: (second :: _ as tail) -> first.name <> second.name && distinct tail
      | [] | [_] -> true
    in
    if not (distinct commands) then Error Invalid_command_registry
    else
      let context = { application = name, version; commands; capabilities; gate; granted } in
      let register descriptor =
        Cmd.v (Cmd.info descriptor.metadata.name ~doc:descriptor.doc ~exits:descriptor.exits)
          Term.(descriptor.term ~granted:(Option.is_some granted) $ const context)
      in
      Ok (Cmd.group (Cmd.info name ?doc ~version) (List.map register descriptors))

let application context = context.application
let commands context = context.commands

(* The rows describe a granted registry's production admission; a registry
   without a granted gate admits production differently and has none. *)
let capabilities context =
  match context.granted with
  | None -> Error Invalid_command_registry
  | Some _ ->
      Ok (List.map (fun ((metadata : metadata), {production; pretend}, declared) ->
        match declared with
        | Endpoints endpoints -> X.external_capability ~name:metadata.name ~endpoints ~production
        | Programs programs ->
          X.external_process_capability ~name:metadata.name ~programs:(List.map snd programs) ~production
        | Nothing ->
          X.capability ~name:metadata.name ~effect_kind:(effect_label metadata.effect_kind) ~production ~pretend)
        context.capabilities)
