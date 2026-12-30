module B = Event_bootstrap
module D = Queue_declaration

type 'a delivery = {
  source : 'a B.event; subscriber : B.subscriber; job : 'a D.job;
}
type 'a t = { event : 'a B.event; deliveries : 'a delivery list }
type planned = Plan : 'a t -> planned
let deliveries plan = plan.deliveries
let event plan = plan.event
let job d = d.job
let slot d = d.subscriber.slot
let order d = d.subscriber.order
let name d = d.subscriber.name
let version d = d.subscriber.version
let ( let* ) = Result.bind

let delivery source ~name ~version ~slot ~order ~job_name ~job_version =
  let* listener = B.listener source ~name ~version ~slot ~order in
  let* job = D.declare_event_job ~slot ~name:job_name ~version:job_version ~codec:(B.codec source)
    |> Result.map_error (fun D.Invalid_declaration -> B.Invalid_declaration) in
  Ok {source; subscriber=B.subscriber listener; job}

type mode = Synchronous | Queued of { job_name : string; job_version : int }
type listener = { name:string; version:int; slot:int; order:int; mode:mode }
type description = { name:string; version:int; codes:string list; max_bytes:int; listeners:listener list }
type catalog = { jobs : Queue_bootstrap.registry; descriptions : description list }

let describe (s:B.subscriber) mode = {name=s.name; version=s.version; slot=s.slot; order=s.order; mode}
let queued d = describe d.subscriber (Queued {job_name=D.name d.job; job_version=D.version d.job})
let rec distinct = function
  | [] -> true
  | first :: rest ->
      not (List.exists (fun (next:listener) ->
        first.slot=next.slot || first.name=next.name || first.order=next.order ||
        (first.mode <> Synchronous && first.mode=next.mode)) rest) && distinct rest

let make event deliveries =
  if deliveries=[] || List.compare_length_with deliveries 8 > 0 then Error B.Limit
  else if not (List.for_all (fun d -> B.same_event d.source event) deliveries) then Error B.Foreign_declaration
  else if not (distinct (List.map queued deliveries)) then Error B.Duplicate
  else Ok {event; deliveries=List.sort (fun a b -> Int.compare (order a) (order b)) deliveries}

let checked jobs plan = List.for_all (fun d -> Queue_bootstrap.contains jobs d.job) plan.deliveries
let descriptions catalog = catalog.descriptions
let jobs catalog = catalog.jobs

module Keys = Map.Make(struct
  type t = string * int
  let compare (a,v) (b,w) = match String.compare a b with 0 -> Int.compare v w | n -> n
end)

let catalog ~synchronous ~jobs plans =
  if List.compare_length_with plans 64 > 0 then Error B.Limit else
  let add_sync entries (d:B.description) =
    Keys.add (d.name,d.version) {name=d.name; version=d.version; codes=d.codes; max_bytes=d.max_bytes;
      listeners=List.map (fun spec -> describe spec Synchronous) d.subscribers} entries in
  let sync = List.fold_left add_sync Keys.empty (B.descriptions synchronous) in
  let rec combine entries = function
    | [] when Keys.cardinal entries > 64 -> Error B.Limit
    | [] -> Ok {jobs; descriptions=List.map snd (Keys.bindings entries)}
    | Plan plan :: rest ->
        let event = plan.event in
        let name, version = B.name event, B.version event in
        let key = name,version in
        let* base = match Keys.find_opt key entries with
          | None -> Ok {name;version;codes=D.Codec.codes (B.codec event);max_bytes=D.Codec.max_bytes;listeners=[]}
          | Some d when List.exists (fun l -> l.mode <> Synchronous) d.listeners -> Error B.Duplicate
          | Some d when B.contains synchronous event -> Ok d
          | Some _ -> Error B.Foreign_declaration in
        let listeners = base.listeners @ List.map queued plan.deliveries in
        if not (checked jobs plan) then Error B.Missing_binding
        else if List.length listeners > 8 then Error B.Limit
        else if not (distinct listeners) then Error B.Duplicate
        else
          let listeners = List.sort (fun (a:listener) b -> Int.compare a.order b.order) listeners in
          combine (Keys.add key {base with listeners} entries) rest in
  combine sync plans
