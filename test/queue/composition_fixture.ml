open Framework_db
module P = Queue_producer
module Service = Demo_work_submission
module B = Queue_bootstrap
module U = Postgres.Unit_of_work
module W = Postgres.Work
module Q = Query

let ( let* ) = Result.bind
let get = function Ok x -> x | Error _ -> failwith "unexpected fixture error"
let failed expected = function
  | Error actual when actual = expected -> ()
  | _ -> failwith "unexpected work outcome"

let bump =
  let table = Q.table "queue_composition_fixture" in
  let column = Q.column table "marker" Sql_type.int64 in
  Q.update table ~params:(Sql_type.scalar Sql_type.int64)
    [Q.set column (Q.param Sql_type.int64)] ~where:Q.all

let run ~stdenv config pool =
  let job = Service.job in
  let registry = get (B.registry [B.Declare job] [B.bind job (fun _ _ -> B.Done)]) in
  let bind pool = get (Service.bind ~pool registry) in
  let first = bind pool and second = bind pool in
  let key i = get (P.operation_id (Printf.sprintf "%032x" (5000+i))) in
  let delay = get (P.delay 0L) in
  let borrow f = U.run (Postgres.unit_of_work pool) f in
  let mutate work value = W.with_access ~pool work (fun access ->
    let* changed = W.exec access bump value in
    if changed = 1 then Ok () else Error Error.Invalid_data) in
  let enqueue t token work i = Service.enqueue t token ~work (key i) ~delay Service.Count in
  let fresh i work = Service.with_admission first ~work (fun token ->
    let* id = enqueue first token work i in
    let* () = mutate work (P.job_id_to_int64 id) in Ok ()) in

  if Array.length Sys.argv = 2 && Sys.argv.(1) = "uncertain" then begin
    failed Error.Commit_unknown (borrow (fresh 99));
    print_endline "commit_unknown"
  end else begin
  let closed_veto = get (borrow (fun work ->
    let* () = fresh 1 work in Ok (W.rollback_veto work))) in
  get (borrow (fun work ->
    Domain.join (Domain.spawn closed_veto);
    closed_veto ();
    W.guard ~pool work (fun () -> Ok ())));

  failed Error.Conflict (borrow (fresh 1));
  failed Error.Rollback_only (borrow (fun work ->
    let* () = mutate work 771L in ignore (fresh 1 work); Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    let* () = fresh 2 work in Error Error.Rollback_only));
  failed Error.Rollback_only (borrow (fun work ->
    ignore (Service.with_admission first ~work (fun a ->
      let* _ = enqueue first a work 3 in
      ignore (enqueue first a work 4); Ok ()));
    Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    let* admission = Service.with_admission first ~work (fun a ->
      let* _ = enqueue first a work 5 in Ok a) in
    failed Error.Closed (enqueue first admission work 6);
    Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    ignore (Service.with_admission first ~work (fun a ->
      failed Error.Closed (enqueue second a work 7); Ok ()));
    Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    ignore (Service.with_admission first ~work (fun a ->
      Eio.Switch.run (fun sw ->
        let child = Eio.Fiber.fork_promise ~sw (fun () -> enqueue first a work 8) in
        failed Error.Concurrent_use (Eio.Promise.await_exn child));
      Ok ()));
    Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    (try ignore (Service.with_admission first ~work (fun a ->
       let* _ = enqueue first a work 9 in raise Exit)) with Exit -> ());
    Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    let* () = mutate work 772L in
    ignore (Service.with_admission first ~work (fun _ -> Ok ()));
    Ok ()));

  get (Postgres.with_pool ~stdenv config (fun foreign_pool ->
    let foreign = bind foreign_pool in
    failed Error.Rollback_only (borrow (fun work ->
      let* () = mutate work 773L in
      failed Error.Closed (Service.with_admission foreign ~work (fun _ -> Ok ())); Ok ()));
    failed Error.Rollback_only (borrow (fun work ->
      ignore (Service.with_admission first ~work (fun a ->
        failed Error.Rollback_only (U.run (Postgres.unit_of_work foreign_pool) (fun foreign_work ->
          failed Error.Closed (enqueue foreign a foreign_work 10); Ok ()));
        Ok ()));
      Ok ())); Ok ()));
  failed Error.Rollback_only (borrow (fun work ->
    let* () = mutate work 774L in
    let foreign = Domain.spawn (fun () -> W.guard ~pool work (fun () -> Ok ())) in
    failed Error.Closed (Domain.join foreign);
    Ok ()));
  (* The same producer and pool can own two simultaneous units. An admission
     from one may never join the other, even on that other unit's own fiber. *)
  Eio.Switch.run (fun sw ->
    let ticket, send = Eio.Promise.create () in
    let outsider = Eio.Fiber.fork_promise ~sw (fun () -> borrow (fun other_work ->
      let admission = Eio.Promise.await ticket in
      failed Error.Closed (enqueue first admission other_work 13);
      Ok ())) in
    failed Error.Rollback_only (borrow (fun work -> Service.with_admission first ~work (fun admission ->
      let* _ = enqueue first admission work 14 in
      Eio.Promise.resolve send admission;
      failed Error.Rollback_only (Eio.Promise.await_exn outsider);
      Ok ()))));
  (* The callback is over, but its outer transaction can still commit or
     roll back. A rejected call against another work must veto both units. *)
  let late_rejection ~cross_domain =
    Eio.Switch.run (fun sw ->
      let ticket, publish = Eio.Promise.create () in
      let outsider = Eio.Fiber.fork_promise ~sw (fun () -> borrow (fun other_work ->
        let expired = Eio.Promise.await ticket in
        let misuse () = enqueue first expired other_work 15 in
        let outcome = if cross_domain then Domain.join (Domain.spawn misuse) else misuse () in
        failed Error.Closed outcome;
        Ok ())) in
      failed Error.Rollback_only (borrow (fun originating_work ->
        let* expired = Service.with_admission first ~work:originating_work (fun token ->
          let* _ = enqueue first token originating_work 16 in Ok token) in
        let* () = mutate originating_work 775L in
        Eio.Promise.resolve publish expired;
        failed Error.Rollback_only (Eio.Promise.await_exn outsider);
        Ok ()))) in
  late_rejection ~cross_domain:false;
  late_rejection ~cross_domain:true;
  (* Nested admissions in the same work re-read the held gate. *)
  get (borrow (fun work -> Service.with_admission first ~work (fun a ->
    let* () = fresh 11 work in
    let* _ = enqueue first a work 12 in Ok ())));
  print_endline "composed"
  end

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = get (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_PRODUCER_URI") ()) in
  get (Postgres.with_pool ~stdenv config (fun pool -> run ~stdenv config pool; Ok ()))
