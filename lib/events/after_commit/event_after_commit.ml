open Framework_db
module B = Event_bootstrap
module P = Framework_events
module W = Postgres.Work
module U = Postgres.Unit_of_work

type 'a target = {declaration : 'a B.event; publisher : 'a P.publisher}
type staged = Staged : 'a target * string -> staged
type active = {
  pool : Postgres.pool; work : U.t;
  mutable staged : staged list; mutable count : int; mutable encoding : bool;
}
type scope = active option Atomic.t
type outcome = Finished of P.report | Interrupted | Not_started
type notification = {event : string; version : int; outcome : outcome}
type 'a confirmed = {value : 'a; notifications : notification list}

let ( let* ) = Result.bind
let max_notifications = 8
let bind registry declaration =
  let* publisher = B.publisher registry declaration in Ok {declaration; publisher}

let stage scope target value =
  match Atomic.get scope with
  | None -> Error P.Closed
  | Some active ->
      let staged = W.guard ~pool:active.pool active.work (fun () ->
        if active.encoding then Error Error.Concurrent_use
        else if active.count >= max_notifications then Error Error.Busy
        else begin
          active.encoding <- true;
          Fun.protect ~finally:(fun () -> active.encoding <- false) (fun () ->
            match B.encode target.declaration value with
            | None -> Error Error.Invalid_data
            | Some code ->
                active.staged <- Staged (target, code) :: active.staged;
                active.count <- active.count + 1;
                Ok ())
        end) in
      match staged with
      | Ok () -> Ok ()
      | Error Error.Busy -> Error P.Full
      | Error Error.Concurrent_use -> Error P.Busy
      | Error Error.Invalid_data -> Error P.Invalid_payload
      | Error _ -> Error P.Closed

let publisher scope target = Event_capability.issue_deferred (stage scope target)

let report (Staged (target, _)) outcome =
  {event=B.name target.declaration; version=B.version target.declaration; outcome}

let dispatch (Staged (target, code)) =
  match B.decode target.declaration code with
  | None -> Finished (Error P.Invalid_payload)
  | Some value ->
      match P.publish target.publisher value with
      | result -> Finished result
      | exception Eio.Cancel.Cancelled _ -> Interrupted

let skipped entries = List.map (fun entry -> report entry Not_started) entries

let rec deliver = function
  | [] -> []
  | entries when Eio.Fiber.is_cancelled () -> skipped entries
  | entry :: rest ->
      let outcome = dispatch entry in
      let remaining = if outcome = Interrupted then skipped rest else deliver rest in
      report entry outcome :: remaining

let run ~pool f =
  let* value, staged = U.run (Postgres.unit_of_work pool) (fun work ->
    let active = {pool; work; staged=[]; count=0; encoding=false} in
    let scope = Atomic.make (Some active) in
    Fun.protect ~finally:(fun () -> Atomic.set scope None) (fun () ->
      let* value = f work scope in Ok (value, List.rev active.staged))) in
  Ok {value; notifications=deliver staged}
