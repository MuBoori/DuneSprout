type error = Closed | Busy | Not_registered | Invalid_input | Invalid_output | Worker_failed
type declaration_error = Invalid_name
type startup_error = Invalid_config | Invalid_registry

type _ bound =
  | Integer : { minimum : int; maximum : int } -> int bound
  | Bytes : int -> string bound

type ('input, 'output) job = {
  name : string;
  brand : unit ref;
  input : 'input bound;
  output : 'output bound;
  compute : 'input -> 'output;
}

type registration = Job : ('input, 'output) job -> registration

type pending =
  | Request : ('input, 'output) job * 'input *
      ('output, error) result Eio.Promise.u * bool Atomic.t -> pending

type t = {
  owner : Domain.id;
  scope : Eio.Switch.t;
  bindings : (string, unit ref) Hashtbl.t;
  capacity : int;
  pending : pending Queue.t;
  wake : Eio.Condition.t;
  mutable accepting : bool;
  mutable admitted : int;
}

let integer ~min ~max =
  if min > max then None else Some (Integer {minimum=min; maximum=max})

let bytes ~max_bytes =
  if max_bytes < 0 || max_bytes > 262144 then None else Some (Bytes max_bytes)

let accepts : type a. a bound -> a -> bool = fun bound value ->
  match bound with
  | Integer {minimum; maximum} -> value >= minimum && value <= maximum
  | Bytes maximum -> String.length value <= maximum

let job ~name ~input ~output compute =
  let lower = function 'a' .. 'z' -> true | _ -> false in
  let length = String.length name in
  if length < 1 || length > 64 || not (lower name.[0]) ||
     not (String.for_all (function '0' .. '9' | '-' | '_' | '.' -> true | char -> lower char) name)
  then Error Invalid_name
  else Ok {name; brand=ref (); input; output; compute}

let registry registrations =
  if registrations = [] || List.compare_length_with registrations 32 > 0 then Error Invalid_registry else
  let bindings = Hashtbl.create (List.length registrations) in
  let rec add = function
    | [] -> Ok bindings
    | Job job :: _ when Hashtbl.mem bindings job.name -> Error Invalid_registry
    | Job job :: rest -> Hashtbl.add bindings job.name job.brand; add rest in
  add registrations

let run pool job value =
  if pool.owner <> Domain.self () || not pool.accepting ||
     Option.is_some (Eio.Switch.get_error pool.scope)
  then Error Closed
  else (
    Eio.Fiber.check ();
    if not (Option.fold ~none:false ~some:(fun brand -> brand == job.brand)
      (Hashtbl.find_opt pool.bindings job.name)) then Error Not_registered
    else if not (accepts job.input value) then Error Invalid_input
    else if pool.admitted >= pool.capacity then Error Busy
    else
      let response, respond = Eio.Promise.create () in
      let abandoned = Atomic.make false in
      Queue.add (Request (job, value, respond, abandoned)) pool.pending;
      pool.admitted <- pool.admitted + 1;
      match
        Eio.Condition.broadcast pool.wake;
        let result = Eio.Promise.await response in
        Eio.Fiber.check ();
        result
      with
      | result -> result
      | exception ex ->
          Atomic.set abandoned true;
          raise ex)

let dispatch pool executor =
  let execute (Request (job, value, respond, abandoned)) =
    let result = Fun.protect ~finally:(fun () -> pool.admitted <- pool.admitted - 1) (fun () ->
      if Atomic.get abandoned then Error Worker_failed
      else
        match Eio.Executor_pool.submit executor ~weight:1.0 (fun () ->
          if Atomic.get abandoned then Error Worker_failed
          else
            let output = job.compute value in
            if accepts job.output output then Ok output else Error Invalid_output)
        with
        | Ok result -> result
        | Error _ -> Error Worker_failed) in
    Eio.Promise.resolve respond result in
  let rec serve () =
    match Queue.take_opt pool.pending with
    | Some request -> execute request; serve ()
    | None when pool.accepting -> Eio.Condition.await_no_mutex pool.wake; serve ()
    | None -> () in
  serve ()

let with_pool_start ~before_publish ~domain_mgr ~workers ~max_waiting registrations run =
  if workers < 1 || workers > 4 || max_waiting < 0 || max_waiting > 64
  then Error Invalid_config
  else Result.bind (registry registrations) (fun bindings ->
    Eio.Switch.run ~name:"compute scope" @@ fun outer ->
    let ready, start = Eio.Promise.create () in
    let stopping, stop = Eio.Promise.create () in
    Fun.protect ~finally:(fun () ->
      Option.iter (fun pool -> pool.accepting <- false) (Eio.Promise.peek ready);
      Eio.Promise.resolve stop ()) @@ fun () ->
    Eio.Fiber.fork ~sw:outer (fun () ->
      (* Scope-owner cancellation can end a waiting caller before the job
         settles. The service owns dispatch until every accepted job settles. *)
      Eio.Switch.run_protected ~name:"compute service" @@ fun service ->
      let executor = Eio.Executor_pool.create ~sw:service ~domain_count:workers domain_mgr in
      let pool = {
        owner=Domain.self (); scope=service; bindings; capacity=workers+max_waiting;
        pending=Queue.create (); wake=Eio.Condition.create (); accepting=true; admitted=0;
      } in
      for _ = 1 to workers do
        Eio.Fiber.fork ~sw:service (fun () -> dispatch pool executor)
      done;
      before_publish pool stopping;
      Eio.Switch.check service;
      Eio.Promise.resolve start pool;
      Eio.Promise.await stopping;
      pool.accepting <- false;
      Eio.Condition.broadcast pool.wake);
    let pool = Eio.Promise.await ready in
    Eio.Fiber.check ();
    Ok (run pool))


let with_pool ~domain_mgr ~workers ~max_waiting registrations run =
  with_pool_start ~before_publish:(fun _ _ -> ()) ~domain_mgr ~workers ~max_waiting registrations run
