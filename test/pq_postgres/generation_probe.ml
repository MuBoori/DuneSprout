module T = Framework_db_pq_operator
module P = Framework_db.Postgres
module Q = Framework_db.Query
module S = Framework_db.Sql_type
let ok = function Ok v -> v | Error _ -> failwith "operation refused"
let db = function Ok v -> v | Error _ -> failwith "database unavailable"
let expect expected actual = if actual <> Error expected then failwith "wrong decision"
let same a b = if a <> b then failwith "wrong generation evidence"
let table = Q.table "fw_generation_observer"
let id = Q.column table "id" S.int
let serial = Q.column table "serial" (S.text ~max_bytes:64 ())
let read = Q.find table ~params:(S.scalar S.int) (Q.field serial) ~where:(Q.equal id (Q.param S.int))
let get session = match P.find_opt session read 1 with
  | Ok (Some value) -> Ok value | Ok None -> Error Framework_db.Error.Not_found | Error _ as err -> err
let barrier msg = print_endline msg; if read_line () <> "continue" then failwith "fixture stopped"

let run env =
  let argv = Sys.argv in
  let spec seq i = ok (T.generation ~sequence:seq ~bundle:argv.(i) ~sha384:argv.(i+1)) in
  let one = spec 1L 3 and two = spec 2L 5 and refused = spec 2L 7 and revoked = spec 3L 9 in
  let third = spec 3L 13 and fourth = spec 4L 15 in
  let first = argv.(11) and second = argv.(12) in
  let saved = ref None in
  let result = T.with_operator env ~helper:argv.(1) ~socket_parent:argv.(2)
      ~role:"fw_driver" ~database:"postgres" ~revoked_through:0L (fun authority connector ->
    saved := Some connector;
    let current () = db (T.use connector get) in
    expect Framework_db.Error.Closed (T.use connector (fun _ -> failwith "empty connector admitted"));
    ok (T.activate authority one);
    same (current ()) first;
    let domain = Domain.self () in
    Eio_unix.run_in_systhread (fun () ->
      same domain (Domain.self ());
      expect Framework_db.Error.Closed (T.use connector (fun _ -> failwith "off-thread lease"));
      expect T.Unavailable (T.activate authority two);
      expect T.Unavailable (T.revoke authority ~through:4L);
      expect T.Unavailable (T.read_router ~primary:connector ~standby:connector));
    same (current ()) first;
    (* Early candidate has the new server root while the endpoint still uses the old one. *)
    expect T.Unavailable (T.activate authority two);
    same (current ()) first;
    expect T.Unavailable (T.activate authority refused);
    barrier "replace_sources";
    let held, hold = Eio.Promise.create () and release, finish = Eio.Promise.create () in
    Eio.Fiber.both
      (fun () -> db (T.use connector (fun session ->
        same (db (get session)) first;
        Eio.Promise.resolve hold ();
        Eio.Promise.await release;
        Result.map (same first) (get session))))
      (fun () ->
        Eio.Promise.await held;
        (* The first lease forces another physical connection after its source was changed. *)
        same (current ()) first;
        barrier "rotate_server";
        ok (T.activate authority two);
        expect T.Superseded (T.activate authority one);
        expect T.Busy (T.activate authority revoked);
        same (current ()) second;
        barrier "observe_overlap";
        Eio.Promise.resolve finish ());
    ok (T.revoke authority ~through:1L);
    same (current ()) second;
    let pre_crl = T.with_operator env ~helper:argv.(1) ~socket_parent:argv.(2)
        ~role:"fw_driver" ~database:"postgres" ~revoked_through:2L (fun independent check ->
      expect T.Superseded (T.activate independent two);
      ok (T.activate independent revoked);
      same first (db (T.use check get))) in
    same (Ok ((),T.Clean)) pre_crl;
    barrier "revoke_certificate";
    expect T.Unavailable (T.activate authority revoked);
    same (current ()) second;
    let held, hold = Eio.Promise.create () and resumed, resume = Eio.Promise.create () in
    Eio.Fiber.both
      (fun () -> expect Framework_db.Error.Closed (T.use connector (fun session ->
        Eio.Promise.resolve hold ();
        Eio.Promise.await resumed;
        get session)))
      (fun () ->
        Eio.Promise.await held;
        ok (T.revoke authority ~through:2L);
        expect Framework_db.Error.Closed (T.use connector (fun _ -> failwith "withdrawn lease"));
        expect T.Superseded (T.activate authority two);
        barrier "observe_withdrawal";
        Eio.Promise.resolve resume ());
    ok (T.activate authority third);
    let held, hold = Eio.Promise.create () and elapsed, deadline = Eio.Promise.create () in
    Eio.Fiber.both
      (fun () -> expect Framework_db.Error.Closed (T.use connector (fun session ->
        Eio.Promise.resolve hold ();
        Eio.Promise.await elapsed;
        get session)))
      (fun () ->
        Eio.Promise.await held;
        ok (T.activate authority fourth);
        Eio.Time.sleep (Eio.Stdenv.clock env) 5.5;
        same second (current ());
        barrier "bounded_retirement";
        Eio.Promise.resolve deadline ());
    true) in
  (match result with Ok (true,T.Clean) -> () | _ -> failwith "operator cleanup");
  expect Framework_db.Error.Closed (T.use (Option.get !saved) (fun _ -> failwith "escaped scope"));
  print_endline "qualified"

(* Tests supply the same private generation to each newly created operator.
   Only the active pool is reused for the warm reads. *)
let benchmark env =
  let helper, parent, bundle, digest, expected =
    Sys.argv.(2), Sys.argv.(3), Sys.argv.(4), Sys.argv.(5), Sys.argv.(6) in
  let generation = ok (T.generation ~sequence:1L ~bundle ~sha384:digest) in
  let clock = Eio.Stdenv.mono_clock env in
  let timed f =
    let start = Eio.Time.Mono.now clock in
    f ();
    let elapsed = Mtime.span start (Eio.Time.Mono.now clock) in
    Mtime.Span.to_float_ns elapsed /. 1e6 in
  for trial = 1 to 35 do
    let result = T.with_operator env ~helper ~socket_parent:parent ~role:"fw_driver"
      ~database:"postgres" ~revoked_through:0L (fun authority connector ->
        let elapsed = timed (fun () -> ok (T.activate authority generation)) in
        let read_current () = same expected (db (T.use connector get)) in
        read_current ();
        if trial > 3 then Printf.printf "activation %.6f\n" elapsed;
        if trial = 35 then begin
          for _warm = 1 to 8 do read_current () done;
          for _sample = 1 to 128 do
            Printf.printf "read %.6f\n" (timed read_current)
          done
        end) in
    same (Ok ((), T.Clean)) result
  done

let () =
  if Array.length Sys.argv = 7 && Sys.argv.(1) = "--benchmark"
  then Eio_main.run benchmark
  else Eio_main.run run
