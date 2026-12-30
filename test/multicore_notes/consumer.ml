open Framework_db
module H = Framework_http.Http
module B = Framework_http_bootstrap
module M = B.Multicore
module P = Postgres

let get = function Ok value -> value | Error _ -> failwith "fixture setup failed"
let note = Query.table "public_notes"
let id = Query.column note "id" Sql_type.int64
let text = Sql_type.text ~max_bytes:256 ()
let body = Query.column note "body" text
let select = Query.Read.find note ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field body) ~where:(Query.equal id (Query.param Sql_type.int64))
let update = Query.update note ~params:(Sql_type.pair (Sql_type.scalar text) (Sql_type.scalar Sql_type.int64))
  [Query.set body (Query.left (Query.param text))]
  ~where:(Query.equal id (Query.right (Sql_type.scalar text) (Query.param Sql_type.int64)))

let config ?(max_waiting=0) name =
  get (P.Config.runtime ~uri:(Sys.getenv name) ~max_connections:2 ~max_waiting
         ~statement_timeout_ms:20000 ~lock_timeout_ms:15000 ())

let notes pool ~prefix ~busy_text =
  let route = get (H.public_numeric_get ~name:"notes.show"
    ~prefix:(get (Framework_core.Safe_url.of_string "/notes")) ~parameter:"id"
    ~reason:"Public fixture notes") in
  let show () value =
    match P.use pool (fun session ->
      P.find_opt session (Query.Adapter.read_statement select) (H.Numeric_id.to_int64 value)) with
    | Ok (Some note_body) -> H.text (prefix ^ note_body)
    | Ok None -> H.text ~status:404 "Missing"
    | Error Error.Busy -> H.text ~status:503 busy_text
    | Error _ -> H.text ~status:503 "Unavailable" in
  get (H.create [H.route_numeric route show])

let listen env stdenv ~dual ~benchmark ~max_waiting =
  let listener = get (B.validate ~clock:env#mono_clock ~port:0 ~max_connections:8
    ~request_timeout:25. ~keep_alive:benchmark ()) in
  let config = config ~max_waiting "FRAMEWORK_TEST_APP_URI" in
  let stop, seal = Eio.Promise.create () in
  let command () =
    let input = Eio.Buf_read.of_flow ~max_size:32 env#stdin in
    let rec next () =
      match Eio.Buf_read.line input with
      | "stop" -> Eio.Promise.resolve seal ()
      | "cpu" when benchmark ->
          let times = Unix.times () in
          Printf.printf "CPU %.6f %.6f\n%!" times.tms_utime times.tms_stime;
          next ()
      | _ -> failwith "unexpected control" in
    next () in
  let on_listening port = Printf.printf "READY %d\n%!" port in
  if dual then (
    let first, second = get (P.Domain_pools.prepare ~stdenv config) in
    let with_app context serve =
      let label, slot = match M.worker context with First -> "first", first | Second -> "second", second in
      P.Domain_pools.with_pool ~stdenv:(M.stdenv context) slot (fun pool ->
        let prefix = if benchmark then "" else label ^ " " in
        let busy_text = if benchmark then "Busy" else "Unavailable" in
        serve (M.application (notes pool ~prefix ~busy_text));
        Ok ())
      |> Result.map_error (fun _ -> ()) in
    Eio.Fiber.both command (fun () -> get (M.run ~env ~stop listener ~with_app ~on_listening))
  ) else
    get (P.with_pool ~stdenv config (fun pool ->
      Result.bind (P.use pool (fun _ -> P.use pool (fun _ -> Ok ()))) (fun () ->
      Eio.Fiber.first command (fun () ->
        Eio.Switch.run (fun sw ->
          get (B.run_validated ~sw ~net:env#net ~trace_random:env#secure_random
                 ~on_listening listener (notes pool ~prefix:"" ~busy_text:"Busy"))));
      Ok ())))

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match Array.to_list Sys.argv with
  | [_; "publish"] ->
      Result.fold ~ok:Fun.id ~error:(fun e -> failwith (Error.message e)) (P.with_connection ~stdenv (config "FRAMEWORK_TEST_EDITOR_URI") (fun session ->
        P.transaction session (fun () -> match P.exec session update ("published", 1L) with
          | Ok 1 -> Ok () | Ok _ -> Error Error.Not_found | Error _ as error -> error)));
      print_endline "published"
  | [_; "serve"] -> listen env stdenv ~dual:true ~benchmark:false ~max_waiting:0
  | [_; ("bench-single" | "bench-dual" as mode); ("0" | "16" as waiting)] ->
      listen env stdenv ~dual:(mode = "bench-dual") ~benchmark:true ~max_waiting:(int_of_string waiting)
  | _ -> failwith "expected fixture mode"
