module O = Framework_db_pq_operator
module W = O.Wal_receiver
module F = W.Floor_store

let ( let* ) = Result.bind
let parse_nonnegative value =
  match Int64.of_string_opt value with
  | Some n when n >= 0L && Int64.to_string n = value -> n
  | _ -> exit 2

let validated f = match f with Ok value -> value | Error _ -> exit 2

let run env operation cluster_id timeline physical_role endpoint_key value =
  let stdenv = (env :> Caqti_eio.stdenv) in
  let cluster = validated (W.cluster_id cluster_id) in
  let timeline = validated (W.timeline (parse_nonnegative timeline)) in
  let pin = W.identity ~cluster ~timeline in
  let key = validated (F.key ~pin ~physical_role ~endpoint_key) in
  let uri = Sys.getenv "FW_WAL_FLOOR_URI" in
  let login = Sys.getenv "FW_WAL_FLOOR_LOGIN" in
  let result =
    if operation = "raise" then
      let* writer = F.writer ~login ~uri in
      let* floor = F.raise_to ~stdenv writer key ~requested:(parse_nonnegative value) in
      Ok (Int64.to_string floor)
    else
      let* reader = F.reader ~login ~uri in
      if operation = "read" then
        let* floor = F.read ~stdenv reader key in
        Ok (Int64.to_string floor)
      else
        let generation = validated (O.generation ~sequence:(parse_nonnegative value)
            ~bundle:"/fixture/physical.bundle" ~sha384:(String.make 96 'a')) in
        let sql_generation = validated (O.generation ~sequence:1L
            ~bundle:"/fixture/sql.bundle" ~sha384:(String.make 96 'b')) in
        let receiver = validated (W.private_receiver ~directory:(Sys.getenv "FW_WAL_FLOOR_RECEIVER_DIR")) in
        let reconnect = validated (W.reconnect ~retries:2 ~initial_ms:200 ~maximum_ms:400) in
        let* approval = F.approve ~stdenv reader key ~sql_role:"fixture_sql"
            ~sql_generation ~generation ~receiver ~reconnect in
        let* () =
          if operation = "check-after" then (
            print_endline "ready";
            match read_line () with "check" -> Ok () | _ -> Error F.Invalid)
          else Ok () in
        let* () = F.check_current ~stdenv approval in
        Ok "admitted" in
  match result with
  | Ok value -> print_endline value
  | Error F.Commit_unknown -> print_endline "commit_unknown"
  | Error _ -> print_endline "refused"

let () =
  Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_; "read"; cluster; timeline; role; endpoint] ->
      run env "read" cluster timeline role endpoint ""
  | [_; ("raise" | "admit" | "check-after" as operation); cluster; timeline; role; endpoint; value] ->
      run env operation cluster timeline role endpoint value
  | _ -> exit 2
