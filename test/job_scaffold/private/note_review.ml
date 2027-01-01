open Framework_db
module G = Account_service.Recipient
module Q = Query
module W = Postgres.Work
let ( let* ) = Result.bind

type view =
  | Editable of { id : int64; revision : int64; body : string }
  | Read_only of string
  | Submitted of { body : string; received : bool }

type edit = Edit of string
let edit s = Option.map (fun _ -> Edit s) (Owner_notes.body s)

module Rule = struct
  type target = int64 * int64
  type state = { key : target; job : int64 option }
  type action = Submit
  let target s = s.key
  let equal_target (a : target) b = a = b
  let equal_action Submit Submit = true
  let actions {key = _,revision; job} =
    match job with
    | None when revision < Int64.max_int -> [Submit]
    | None | Some _ -> []
end
module Review = Framework_core.Workflow.Make (Rule)

let notes = Q.table "fw_owner_notes"
let n = Sql_type.int64
let optional = Sql_type.option n
let text = Sql_type.text ~max_bytes:Owner_notes.max_body_bytes ()
let id = Q.column notes "id" n
let owner = Q.column notes "owner_id" n
let rev = Q.column notes "revision" n
let body = Q.column notes "body" text
let job = Q.column notes "review_job_id" optional
let state = Q.pair (Q.pair (Q.field id) (Q.field rev)) (Q.field job)
let listing = Q.select notes ~params:(Sql_type.scalar n) (Q.pair state (Q.field body))
    ~where:(Q.equal owner (Q.param n)) ~order_by:[Q.asc id] ~limit:10
let owned who which = Q.and_ (Q.equal owner who) (Q.equal id which)
let current = Q.Params.(build (n @: last n)) @@ fun params who which ->
  Q.find notes ~params state ~where:(owned who which)
let save = Q.Params.(build (n @: n @: n @: n @: text @: last optional)) @@
  fun params who which expected next contents receipt ->
    Q.update notes ~params [Q.set rev next; Q.set body contents; Q.set job receipt]
      ~where:(Q.and_ (owned who which) (Q.and_ (Q.equal rev expected) (Q.is_null job)))

(* Each note has exactly one submission. The high half names the operation
   in this disposable application. Never take this ID from a form. *)
let operation_id id = Printf.sprintf "6e6f746572657631%016Lx" id

let list ~pool grant = G.access_owned ~pool grant @@ fun access who ->
  let* rows = W.collect access listing who in
  let view ((key,job),body) =
    match Review.offers {key; job}, job with
    | [{target = id,revision; action = Submit}], None -> Ok (Editable {id; revision; body})
    | [], None -> Ok (Read_only body)
    | [], Some job_id ->
        let* received = App_jobs.receipt_present access App_jobs.ping
            ~operation_id:(operation_id (fst key)) ~job_id in
        Ok (Submitted {body; received})
    | _ -> Error Error.Invalid_data in
  let rec loop acc = function
    | [] -> Ok (List.rev acc)
    | row :: rest -> let* item = view row in loop (item :: acc) rest in
  loop [] rows

let submit ~pool grant ~id ~revision (Edit contents) =
  G.run_owned ~pool grant @@ fun work who ->
    let load (which,_) = W.with_access ~pool work @@ fun access ->
      let* row = W.find_opt access current (who,which) in
      Ok (Option.map (fun (key,job) -> {Rule.key; job}) row) in
    let perform (approved : Review.approval) =
      let which,expected = approved.offer.target in
      (* Only a fresh Submit approval has a representable successor. *)
      let* job_id = App_jobs.dispatch ~pool ~work App_jobs.ping ~operation_id:(operation_id which) in
      W.with_access ~pool work @@ fun access ->
        let* changed = W.exec access save
            (who,(which,(expected,(Int64.succ expected,(contents,Some job_id))))) in
        match changed with
        | 1 -> Ok ()
        | 0 -> Error Error.Not_found
        | _ -> Error Error.Invalid_data in
    Review.run ~target:(id,revision) ~action:Submit ~denied:Error.Not_found ~load ~perform
