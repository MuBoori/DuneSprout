module P = Framework_db.Postgres
module J = App_jobs
let get = function Ok x -> x | Error e -> failwith (Framework_db.Error.code e)
let operation_id = "123456789abcdef0123456789abcdef0"
let () = Eio_main.run @@ fun env ->
  assert (Sys.getenv "FRAMEWORK_ENV" = "test");
  let config = get (P.Config.local_runtime ~user:"framework_owner_notes"
    ~uri:(Sys.getenv "FRAMEWORK_OWNER_NOTES_DATABASE_URL") ()) in
  get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config @@ fun pool ->
    let run f = P.Unit_of_work.run (P.unit_of_work pool) f in
    let dispatch work = J.dispatch ~pool ~work J.ping ~operation_id in
    let receipt job ~operation_id ~job_id =
      run (fun work -> P.Work.with_access ~pool work (fun access ->
        J.receipt_present access job ~operation_id ~job_id)) in
    (match Sys.argv.(1) with
    | "rollback" ->
        assert (run (fun work -> ignore (get (dispatch work)); Error Framework_db.Error.Conflict)
                = Error Framework_db.Error.Conflict);
        assert (Result.is_error (run (fun work ->
          ignore (J.dispatch ~pool ~work J.ping ~operation_id:"invalid"); Ok ())))
    | "commit" ->
        let job_id = get (run dispatch) in
        assert (job_id > 0L);
        assert (receipt J.ping ~operation_id ~job_id = Ok false);
        print_endline (Int64.to_string job_id);
        assert (run dispatch = Error Framework_db.Error.Conflict);
        assert (match J.dispatch_now ~pool J.ping ~operation_id with
          | Committed {receipt_present=false; _} -> true | _ -> false)
    | "standalone" ->
        assert (match J.dispatch_now ~pool J.ping ~operation_id:(String.make 32 'a') with
          | Committed {receipt_present=false; _} -> true | _ -> false)
    | "replay" ->
        assert (match J.dispatch_now ~pool J.ping ~operation_id:(String.make 32 'a') with
          | Committed {phase=Terminal Succeeded; receipt_present=true} -> true | _ -> false)
    | "status" ->
        let job_id = Int64.of_string Sys.argv.(2) in
        assert (receipt J.ping ~operation_id ~job_id = Ok true);
        assert (Result.is_error (receipt J.ping ~operation_id ~job_id:(Int64.succ job_id)));
        assert (Result.is_error (receipt J.ping ~operation_id:(String.make 32 'b') ~job_id));
        assert (Result.is_error (receipt J.ping ~operation_id:"invalid" ~job_id));
        assert (Result.is_error (receipt J.other ~operation_id ~job_id));
        assert (Result.is_error (receipt J.unregistered ~operation_id ~job_id));
        assert (match J.status ~pool J.ping ~operation_id with
          | Committed {phase=Terminal Succeeded; receipt_present=true} -> true | _ -> false)
    | _ -> assert false);
    Ok ())
