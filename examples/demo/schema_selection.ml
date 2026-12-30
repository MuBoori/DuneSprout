type manifest = Inspect | Routes
type t = List_contracts | Contract of string | Operation of string

let select ~contract ~operation =
  match contract,operation with
  | None,None -> Ok List_contracts
  | Some name,None -> Ok (Contract name)
  | None,Some operation -> Ok (Operation operation)
  | Some _,Some _ -> Error "Choose either CONTRACT or --operation"

let manifest operation = match operation with
  | "inspect" -> Some Inspect
  | "routes" -> Some Routes
  | _ -> None

(* Notes commands resolve to the newest notes contract this binary embeds:
   [notes-output-v4] (adds grant_required, grant_invalid, grant_expired and
   grant_exhausted: the demo's operator grants) in the demo,
   [notes-output-v3] (adds grant_unavailable and grant_mismatch, from audit
   store v2) in generated starters; v2 added audit_unavailable. Published documents are frozen; a new error code
   publishes a new version. *)
let notes_contracts = ["notes-output-v4"; "notes-output-v3"; "notes-output-v2"; "notes-output-v1"]

(* [audit-output-v4] adds audit_grant_use_mismatch (audit:verify
   cross-checks the grant use rows); v3 added audit:upgrade, both key pins,
   the installation and the grant codes; v2 added audit_install_missing and
   the resumed install. *)
let audit_contracts = ["audit-output-v4"; "audit-output-v3"; "audit-output-v2"; "audit-output-v1"]

(* [db-*-v3] and [ops-status-output-v2] add audit_unavailable and
   grant_unavailable: the read gate refuses a read before any effect while
   the audit store does not admit work yet (audit store v2). Each operation
   resolves to the newest version this binary embeds. *)
(* v4 adds the operator grant codes of the demo's production gate. *)
let catalog_contracts name = [name ^ "-v4"; name ^ "-v3"; name ^ "-v2"]

let fixed_contracts = function
  | "notes:add" | "notes:create" | "notes:find" | "notes:list" | "notes:update" | "notes:delete" ->
      notes_contracts
  | "audit:install" | "audit:key-init" | "audit:upgrade" | "audit:verify" -> audit_contracts
  | "ops:status" -> ["ops-status-output-v3"; "ops-status-output-v2"; "ops-status-output-v1"]
  (* The demo's operator grants add grant_invalid (a grant in development or
     test) to the local-only queue and event contracts. *)
  | "event:publish" | "event:status" -> ["event-output-v3"; "event-output-v2"]
  (* v2 adds external commands with their declared endpoints (outbound-01), v3
     those with their declared programs (outbound-02); starters and
     framework-scheduler have none and embed v1. *)
  | "capabilities" -> ["capabilities-output-v3"; "capabilities-output-v2"; "capabilities-output-v1"]
  | "queue:failed" -> ["queue-failed-output-v2"; "queue-failed-output-v1"]
  | "queue:submit" | "queue:status" -> ["queue-submission-output-v3"; "queue-submission-output-v2"]
  | "queue:work" -> ["queue-work-output-v4"; "queue-work-output-v3"]
  | "queue:prune" -> ["queue-prune-output-v3"; "queue-prune-output-v2"]
  | "queue:retry" | "queue:retry-status" | "queue:forget-retry" -> ["queue-retry-output-v3"; "queue-retry-output-v2"]
  | "db:columns" | "db:has-index" | "db:indexes" | "db:show" | "db:table" as operation ->
      catalog_contracts ("db-" ^ String.sub operation 3 (String.length operation - 3))
  | operation -> Option.to_list (match operation with
  | "schema" -> Some "schema-output-v1"
  | "outbound:status" -> Some "outbound-status-output-v1"
  (* The common envelope: its data is {"calls": [{"endpoint", "result"}]}. *)
  | "outbound:check" -> Some "cli-output-v1"
  | "process:status" -> Some "process-status-output-v1"
  (* The common envelope: its data is {"runs": [{"program", "result"}]}. *)
  | "process:check" -> Some "cli-output-v1"
  | "docs" -> Some "docs-output-v1"
  | "verify" -> Some "verify-output-v1"
  | "migrate:snapshots" -> Some "migrate-snapshots-v1"
  | "migrate:bootstrap" -> Some "migrate-bootstrap-v1"
  | "migrate" | "migrate:rollback" | "migrate:status" -> Some "migrate-output-v1"
  | "migrate:index" | "migrate:index-plans" | "migrate:index-status" | "migrate:index-recover" ->
      Some "migrate-index-output-v1"
  | "make:migration" | "make:migration:preview" -> Some "make-migration-output-v2"
  | "make:job" | "make:job:preview" -> Some "make-job-output-v1"
  | "make:package" | "make:package:preview" -> Some "make-package-output-v1"
  | "make:policy" | "make:policy:preview" -> Some "make-policy-output-v1"
  | "make:repository" | "make:repository:preview" -> Some "make-repository-output-v1"
  | "make:resource" | "make:resource:preview" -> Some "make-resource-output-v1"
  | _ -> None)

let lookup ~documents ~registered ~version selection : Yojson.Basic.t option =
  let fetch name = Option.map (fun source ->
    `Assoc ["contract", `String name; "document", Yojson.Basic.from_string source])
    (List.assoc_opt name documents) in
  match selection with
  | List_contracts -> Some (`Assoc ["contracts", `List (List.map (fun (name,_) -> `String name) documents)])
  | Contract name -> fetch name
  | Operation operation when registered operation ->
      (match manifest operation with
       | Some kind -> Option.bind (version kind) (fun value -> fetch (Printf.sprintf "%s-output-v%d" operation value))
       | None ->
           match List.find_opt (fun name -> List.mem_assoc name documents) (fixed_contracts operation) with
           | Some name -> fetch name
           | None -> None)
  | Operation _ -> None

let operation =
  let open Cmdliner.Arg in
  value & opt (some string) None & info ["operation"] ~docv:"OPERATION"
    ~doc:"Resolve a reviewed output schema for this registered operation."
