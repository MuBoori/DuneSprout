open Cache_engine
module P = Framework_db.Postgres
module D = Framework_db.Error
module U = P.Unit_of_work
module W = P.Work

type entry = Entry : scoped * 'a Key.t -> entry
type active = {
  pool:P.pool; work:U.t;
  mutable entries:entry list; mutable count:int;
}
type pending = active option Atomic.t
type outcome = Finished of (bool,error) result | Interrupted | Not_started
type 'a confirmed = {value:'a;invalidations:outcome list}

let maximum = 16

let invalidate pending caller key =
  match Atomic.get pending with
  | None -> Error Unavailable
  | Some active ->
      let staged = W.guard ~pool:active.pool active.work (fun () ->
        if active.count >= maximum then Error D.Busy else
        match Cache_fill.scope caller with
        | Error _ -> Error D.Closed
        | Ok scope ->
            active.entries <- Entry (scope,key) :: active.entries;
            active.count <- active.count + 1;
            Ok ()) in
      match staged with
      | Ok () -> Ok ()
      | Error D.Busy -> Error Capacity
      | Error _ -> Error Unavailable

let dispatch (Entry (scope,key)) =
  match Cache_engine.invalidate scope key with
  | result -> Finished result
  | exception Eio.Cancel.Cancelled _ -> Interrupted

let skipped entries = List.map (fun _ -> Not_started) entries
let rec deliver = function
  | [] -> []
  | entries when Eio.Fiber.is_cancelled () -> skipped entries
  | entry :: rest ->
      let outcome = dispatch entry in
      let remaining = if outcome = Interrupted then skipped rest else deliver rest in
      outcome :: remaining

let run ~pool f =
  let* value,entries = U.run (P.unit_of_work pool) (fun work ->
    let active = {pool;work;entries=[];count=0} in
    let pending = Atomic.make (Some active) in
    Fun.protect ~finally:(fun () -> Atomic.set pending None) (fun () ->
      let* value = f work pending in Ok (value,List.rev active.entries))) in
  Ok {value;invalidations=deliver entries}
