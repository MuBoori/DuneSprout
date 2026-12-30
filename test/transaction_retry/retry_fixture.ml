open Framework_db
module P = Postgres
module R = P.Retry

let ( let* ) = Result.bind
let rows = Query.table "retry_rows"
let id = Query.column rows "id" Sql_type.int64
let amount = Query.column rows "amount" Sql_type.int64
let number = Sql_type.scalar Sql_type.int64
let params = Sql_type.pair number number
let put = Query.update rows ~params
    [Query.set amount (Query.left (Query.param Sql_type.int64))]
    ~where:(Query.equal id (Query.right number (Query.param Sql_type.int64)))
let all = Query.select rows ~params:Sql_type.unit (Query.field amount)
    ~where:Query.all ~order_by:[Query.asc id] ~limit:3
let marks = Query.table "retry_marks"
let mark = Query.column marks "mark" Sql_type.int
let insert = Query.insert marks ~params:(Sql_type.scalar Sql_type.int)
    [Query.set mark (Query.param Sql_type.int)] ~returning:(Query.field mark)

let resume () = if read_line () <> "go" then failwith "unexpected test command"

let brief = function
  | Error.Closed -> "closed" | Error.Conflict -> "conflict" | Error.Rollback_only -> "rollback_only"
  | Error.Commit_unknown -> "commit_unknown" | Error.Invalid_config -> "invalid_config"
  | Error.Busy -> "busy" | Error.Timeout -> "timeout" | Error.Nested_transaction -> "nested" | _ -> "other"

let () = Eio_main.run @@ fun env ->
  let scenario = Sys.argv.(1) and max_attempts = int_of_string Sys.argv.(2) in
  let uri = Sys.getenv "FRAMEWORK_RETRY_TEST_URI" in
  let lock_timeout_ms = if scenario = "timeout" then 150 else 4000 in
  let config = Result.get_ok (P.Config.runtime ~max_connections:2 ~max_waiting:0
      ~statement_timeout_ms:5000 ~lock_timeout_ms ~uri ()) in
  Result.get_ok (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let calls = ref 0 and previous = ref None in
    let callback session =
      incr calls;
      Option.iter (fun old -> assert (P.collect old all () = Error Error.Closed)) !previous;
      previous := Some session;
      let* _ = P.find session insert !calls in
      let* amounts = P.collect session all () in
      let write key = P.exec session put (Int64.succ (List.nth amounts (key - 1)), Int64.of_int key) in
      let* () = if scenario = "deadlock" || scenario = "commit" then Result.map ignore (write 1) else Ok () in
      Printf.printf "attempt %d\n%!" !calls;
      resume ();
      match scenario with
      | "update" | "timeout" -> write 1
      | "deadlock" -> write 2
      | "commit" | "ack" | "deferred" | "expired" -> Ok 1
      | "foreign" ->
          P.use pool (fun other -> P.transaction_at P.Serializable other (fun () ->
            let* _ = P.collect other all () in
            print_endline "foreign snapshot";
            resume ();
            P.exec other put (4L, 1L)))
      | "constraint" -> P.find session insert !calls
      | "caller" -> Error Error.Conflict
      | "swallowed" -> ignore (write 1); Ok 1
      | "translated" -> let _ = write 1 in Error Error.Timeout
      | "cancel" -> Eio.Cancel.sub (fun cancel ->
          Eio.Cancel.cancel cancel Exit; Eio.Fiber.check (); assert false)
      | "raise" -> raise Exit
      | "nested" ->
          (match R.run ~pool ~isolation:P.Serializable ~max_attempts:2 (fun _ -> failwith "nested entry") with
           | Error (R.Failed Error.Nested_transaction) -> Ok 1 | _ -> failwith "nested result")
      | _ -> failwith "unknown test scenario" in
    let run () = R.run ~pool ~isolation:(if scenario = "deadlock" then P.Read_committed else P.Serializable)
        ~max_attempts callback in
    let in_scope () = Ok (run ()) in
    let invoke () = match scenario with
      | "ordinary" -> Result.get_ok (P.use pool (fun s -> P.transaction s in_scope))
      | "work" -> Result.get_ok (P.Unit_of_work.run (P.unit_of_work pool) (fun _ -> in_scope ()))
      | "full" -> Result.get_ok (P.use pool (fun _ -> P.use pool (fun _ -> in_scope ())))
      | "expired" ->
          Eio.Switch.run (fun sw ->
            let released, release = Eio.Promise.create () and finished, finish = Eio.Promise.create () in
            Result.get_ok (P.use pool (fun s -> P.transaction s (fun () ->
              Eio.Fiber.fork ~sw (fun () ->
                Eio.Promise.await released;
                Eio.Promise.resolve finish (run ()));
              Ok ())));
            Eio.Promise.resolve release ();
            Eio.Promise.await finished)
      | _ -> run () in
    let outcome =
      match invoke () with
      | Ok _ -> "ok"
      | Error (R.Failed cause) -> brief cause
      | Error (R.Exhausted {cause; attempts}) ->
          let code = match cause with R.Serialization_failure -> "serialization" | R.Deadlock_detected -> "deadlock" in
          Printf.sprintf "%s %d" code attempts
      | exception Eio.Cancel.Cancelled Exit -> "cancelled"
      | exception Exit -> "raised" in
    Printf.printf "%s calls=%d\n%!" outcome !calls;
    Ok ()))
