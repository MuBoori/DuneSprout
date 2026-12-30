type t = { name : string; filename : string }

let letter = function 'a'..'z' -> true | _ -> false
let name_char c = letter c || match c with '0'..'9' | '_' -> true | _ -> false

let plan ~name =
  let length = String.length name in
  if length < 1 || length > 48 || not (letter name.[0] && String.for_all name_char name)
  then Error () else Ok {name; filename=name ^ "_policy.ml"}

let name plan = plan.name
let path plan = "app/policies/" ^ plan.filename
let next_actions = [
  "Review the owner lookup and mutation predicates against the application's repository and grants.";
  "Register the module in a reviewed library that can consume the existing Account_service recipient grants.";
  "Bind the policy to a reviewed protected route and check inspect --json after rebuilding.";
]

let source _ = {|(* Owner policy for a reviewed repository and the existing authenticated grant.
   Load by the verified owner and scoped record key. Preserve owner and revision
   predicates in mutations. Expose only the fields authorized for projection. *)
include (struct
  module G = Account_service.Recipient
  let ( let* ) = Result.bind

  let with_record ~pool grant ~load ~owner apply =
    G.run grant (fun work ->
      G.with_owner ~pool ~work grant (fun ~recipient_id ->
        let* record = load work ~owner_id:recipient_id in
        if Int64.equal recipient_id (owner record) then apply work ~owner_id:recipient_id record
        else Error Framework_db.Error.Not_found))

  let view ~pool (grant : G.read G.grant) ~load ~owner ~project =
    with_record ~pool grant ~load ~owner (fun _ ~owner_id:_ record -> Ok (project record))

  let change ~pool (grant : G.change G.grant) ~load ~owner ~apply =
    with_record ~pool grant ~load ~owner apply
end : sig
  val view : pool:Framework_db.Postgres.pool ->
    Account_service.Recipient.read Account_service.Recipient.grant ->
    load:(Framework_db.Postgres.Unit_of_work.t -> owner_id:int64 -> ('record, Framework_db.Error.t) result) ->
    owner:('record -> int64) -> project:('record -> 'projection) ->
    ('projection, Framework_db.Error.t) result

  val change : pool:Framework_db.Postgres.pool ->
    Account_service.Recipient.change Account_service.Recipient.grant ->
    load:(Framework_db.Postgres.Unit_of_work.t -> owner_id:int64 -> ('record, Framework_db.Error.t) result) ->
    owner:('record -> int64) ->
    apply:(Framework_db.Postgres.Unit_of_work.t -> owner_id:int64 -> 'record ->
      ('outcome, Framework_db.Error.t) result) ->
    ('outcome, Framework_db.Error.t) result
end)
|}

let write ~cwd plan =
  Workspace_file.write ~cwd ~parent:"app" ~directory:"policies" ~filename:plan.filename (source plan)
