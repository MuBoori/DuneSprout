open Cache_engine

type policy = {lease:ttl;wait_ms:int64}
type 'a load_error = Store of error | Compute of 'a | Wait_timeout | Lease_lost
type active = {scope:scoped;now:unit -> Mtime.t;sleep_until:Mtime.t -> unit}
type borrower = {owner:Eio.Private.Fiber_context.t;domain:Domain.id;active:active}
type t = Attached of active | Borrowed of borrower option Atomic.t
type 'a state = Available of 'a | Waiting | Owner of int64
type 'a publication = Published of 'a | Lost

let attach_clock ~clock scope =
  {scope;now=(fun () -> Eio.Time.Mono.now clock);sleep_until=Eio.Time.Mono.sleep_until clock}

let attach ~clock scope = Attached (attach_clock ~clock scope)
let current_owner () = Effect.perform Eio.Private.Effects.Get_context
let with_caller ~clock scope callback =
  let active = attach_clock ~clock scope in
  let state = Atomic.make (Some {active;owner=current_owner ();domain=Domain.self ()}) in
  Fun.protect ~finally:(fun () -> Atomic.set state None) (fun () -> callback (Borrowed state))

let access = function
  | Attached active -> Ok active
  | Borrowed state ->
      match Atomic.get state with
      | Some {domain;owner;active} when Domain.self () = domain && current_owner () == owner -> Ok active
      | _ -> Error Unavailable

let scope t = Result.map (fun active -> active.scope) (access t)
let use t f = let* scope = scope t in f scope

let policy ~lease ~wait_ms =
  if wait_ms < 0L || wait_ms > 30_000L then Error Invalid_input
  else Ok {lease;wait_ms}

let get t key = use t (fun scope -> get scope key)
let put ?tags t key ~ttl value = use t (fun scope -> put ?tags scope key ~ttl value)
let add ?tags t key ~ttl value = use t (fun scope -> add ?tags scope key ~ttl value)
let touch t key ~ttl = use t (fun scope -> touch scope key ~ttl)
let invalidate t key = use t (fun scope -> invalidate scope key)
let invalidate_tag t tag = use t (fun scope -> invalidate_tag scope tag)
let increment t key ~initial ~delta ~ttl =
  use t (fun scope -> increment scope key ~initial ~delta ~ttl)

let store_result = function Ok value -> Ok value | Error error -> Error (Store error)

let owned tx fence expected =
  let* current = live tx fence in
  match current with
  | None -> Ok false
  | Some row ->
      let* serial = lease_owner row.payload in
      Ok (serial = expected)

let try_read scope key address fence lease tags =
  scope.store.run (fun tx ->
    let* cached = live_value tx address key in
    match cached with
    | Some (_,value) -> Ok (Available value)
    | None ->
        let* in_progress = live tx fence in
        match in_progress with
        | Some row -> let* _ = lease_owner row.payload in Ok Waiting
        | None ->
            let* serial = tx.fresh_owner () in
            let* active = make_row ~tags tx lease (Int64.to_string serial) in
            let* () = tx.save fence active in
            Ok (Owner serial))

let commit scope key address fence expected ttl tags value =
  scope.store.run (fun tx ->
    let* ours = owned tx fence expected in
    let* cached = live_value tx address key in
    match cached with
    | Some (_,current) ->
        let* () = if ours then tx.remove fence else Ok () in
        Ok (Published current)
    | None when not ours -> Ok Lost
    | None ->
        let* payload = encode key value in
        let* row = make_row ~tags tx ttl payload in
        let* () = tx.exchange ~from:fence ~into:address row in
        Ok (Published value))

let dispose scope fence expected =
  Eio.Cancel.protect (fun () ->
    ignore (scope.store.run (fun tx ->
      let* ours = owned tx fence expected in
      if ours then tx.remove fence else Ok ())))

let load_owned scope key address fence serial ttl tags compute =
  let settled = ref false in
  let cleanup () =
    if not !settled then
      try dispose scope fence serial with _ -> () in
  Fun.protect ~finally:cleanup (fun () ->
    Eio.Fiber.check ();
    match compute () with
    | Error reason -> Error (Compute reason)
    | Ok value ->
        Eio.Fiber.check ();
        match commit scope key address fence serial ttl tags value with
        | Ok (Published actual) -> settled := true; Ok actual
        | Ok Lost -> settled := true; Error Lease_lost
        | Error Commit_unknown -> settled := true; Error (Store Commit_unknown)
        | Error error -> Error (Store error))

let span_ms ms = Mtime.Span.of_uint64_ns (Int64.mul ms 1_000_000L)

let get_or_compute ?(tags=[]) caller key ~ttl ~policy compute =
  let* t = store_result (access caller) in
  let scope = t.scope in
  let* tags = store_result (checked_tags scope tags) in
  let address = Key.address scope key and fence = Key.fill_address scope key in
  match Mtime.add_span (t.now ()) (span_ms policy.wait_ms) with
  | None -> Error (Store Overflow)
  | Some deadline ->
      let rec attempt interval =
        let* result = store_result (try_read scope key address fence policy.lease tags) in
        match result with
        | Available value -> Ok value
        | Owner serial -> load_owned scope key address fence serial ttl tags compute
        | Waiting ->
            let now = t.now () in
            if Mtime.compare now deadline >= 0 then Error Wait_timeout else
            let next = match Mtime.add_span now (span_ms interval) with
              | Some tick when Mtime.compare tick deadline < 0 -> tick
              | _ -> deadline in
            t.sleep_until next;
            if Mtime.compare (t.now ()) deadline < 0 then attempt (Int64.min 200L (Int64.mul 2L interval)) else
            let* observed = store_result (Cache_engine.get scope key) in
            match observed with Some value -> Ok value | None -> Error Wait_timeout in
      attempt 10L
