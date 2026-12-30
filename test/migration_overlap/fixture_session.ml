module P = Framework_db.Postgres

exception Fresh_connection

let emit = print_endline
let written = function
  | Ok _ -> emit "written"
  | Error _ -> failwith "expected successful fixture write"

let run ~user commands =
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned fixture only";
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = Result.get_ok (P.Config.local_runtime ~user
    ~uri:(Sys.getenv "FRAMEWORK_ROLL_RUNTIME_URI") ()) in
  let rec connect greeting =
    match P.with_connection ~stdenv config (fun session ->
      emit greeting;
      let rec loop () =
        match read_line () with
        | "finish" -> emit "finished"; Ok ()
        | command -> commands session command; loop () in
      loop ()) with
    | Ok () -> ()
    | Error _ -> failwith "fixture connection failed"
    | exception Fresh_connection -> connect "reconnected" in
  connect "ready"
