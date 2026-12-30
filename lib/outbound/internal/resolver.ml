type lookup = host:string -> port:int -> (string list, unit) result

let stable_unique l = List.rev (List.fold_left (fun acc x -> if List.mem x acc then acc else x :: acc) [] l)

let system net ~host ~port =
  match Eio.Net.getaddrinfo ~service:(string_of_int port) net host with
  | entries ->
      (match stable_unique (List.filter_map (fun (entry : Eio.Net.Sockaddr.t) ->
                                    match entry with `Tcp (ip, _) -> Some (ip :> string) | _ -> None) entries) with
       | [] -> Error ()
       | addresses -> Ok addresses)
  | exception Eio.Io _ -> Error ()

(* One in-flight count for the whole process (spec S5: "process-wide caps
   bound DNS resolutions in flight"), shared by every resolver and therefore
   every client. A single Atomic is enough: the only shared state is one
   integer, updated with fetch_and_add/decr, so no compound invariant needs a
   Mutex, and it is safe from any domain. Each admission compares the shared
   count with the resolver's cap, and every resolver has the same cap (below),
   so the process-wide count never exceeds that one cap. *)
let process_in_flight = Atomic.make 0
let release () = Atomic.decr process_in_flight

(* The cap is one number for the whole process (re-review m-1): the first
   [create] fixes it with a CAS from 0, and a later [create] with a different
   cap is refused. Without this, a client created with a higher cap would admit
   up to its cap and starve clients with a lower one. Once set it never
   changes, so a failed CAS can compare with the stored value. *)
let process_cap = Atomic.make 0

type t = { sw : Eio.Switch.t; lookup : lookup; max_in_flight : int; lookups : int Atomic.t }
type outcome = Addresses of string list | Failed | Timed_out | Overloaded

let create ~sw ~max_in_flight lookup =
  if max_in_flight < 1 || max_in_flight > 256 then invalid_arg "Resolver.create";
  if not (Atomic.compare_and_set process_cap 0 max_in_flight) && Atomic.get process_cap <> max_in_flight then
    invalid_arg "Resolver.create: the process-wide cap is already fixed at a different value";
  { sw; lookup; max_in_flight; lookups = Atomic.make 0 }

(* Slot ownership after a reservation: exactly one of the lookup fiber
   (Pending -> Started) or the caller (Pending -> Abandoned) claims it, so the
   slot is released exactly once. The lookup fiber releases only when the
   lookup itself returns; the caller releases only if the fiber never started,
   which happens when [Fiber.fork] does nothing (client switch cancelled) or
   raises (client switch finished, or a call from another domain). *)
type claim = Pending | Started | Abandoned

let resolve t ~clock ~timeout_ms ~host ~port =
  if timeout_ms <= 0 then invalid_arg "Resolver.resolve";
  if Atomic.fetch_and_add process_in_flight 1 >= t.max_in_flight then (release (); Overloaded)
  else begin
    let claim = Atomic.make Pending in
    let abandon () = Atomic.compare_and_set claim Pending Abandoned && (release (); true) in
    let result, resolver = Eio.Promise.create () in
    (* The lookup runs on the client's switch, not the caller's: a timed-out
       or cancelled call leaves it running, and its slot is released only
       when the lookup itself returns (spec S5). *)
    (match Eio.Fiber.fork ~sw:t.sw (fun () ->
       if Atomic.compare_and_set claim Pending Started then begin
         Atomic.incr t.lookups;
         Fun.protect ~finally:release @@ fun () ->
         let value =
           try t.lookup ~host ~port with
           | Eio.Cancel.Cancelled _ ->
               (* Propagate only if the client switch itself is cancelled;
                  a Cancelled leaking out of a lookup's own inner context
                  fails this call, not the whole client (M4). *)
               Eio.Fiber.check (); Error ()
           | _ -> Error () in
         Eio.Promise.resolve resolver value
       end) with
     | () -> ()
     | exception e ->
         (* Eio refused the fork (finished switch or wrong domain): a
            programming error, re-raised as Eio's Invalid_argument after the
            slot is released. *)
         let bt = Printexc.get_raw_backtrace () in
         ignore (abandon ());
         Printexc.raise_with_backtrace e bt);
    if abandon () then begin
      (* The fork did nothing because the client switch is cancelled:
         propagate that cancellation now instead of waiting out the timeout. *)
      Eio.Switch.check t.sw;
      Failed
    end else
      match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds clock (float_of_int timeout_ms /. 1000.))
              (fun () -> Ok (Eio.Promise.await result)) with
      | Ok (Ok (_ :: _ as addresses)) -> Addresses addresses
      | Ok (Ok [] | Error ()) -> Failed
      | Error `Timeout -> Timed_out
  end

let in_flight () = Atomic.get process_in_flight
let lookups t = Atomic.get t.lookups
