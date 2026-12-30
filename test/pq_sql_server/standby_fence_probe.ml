module O = Framework_db_pq_operator
module A = O.Standby_reader
module P = Framework_db.Postgres
module R = P.Read_router
module U = P.Unit_of_work
module Q = Framework_db.Query
module S = Framework_db.Sql_type
module E = Framework_db.Error

let ok = function Ok value -> value | Error _ -> exit 2
let await expected = if read_line () <> expected then exit 3

let () =
  Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_; system_identifier; timeline; server_ca_spki; reader_ca_spki; bundle; sha384; helper; reader_socket; writer_socket] ->
    let lookup : A.declaration =
      { standby_host = String.make 32 '2'; app_host = String.make 32 '3';
        standby_address = "172.30.249.11"; app_address = "172.30.249.12"; port = 5432;
        system_identifier; server_dns = "standby-reader.db.test"; server_ca_spki;
        reader_role = "qualification_replica"; database = "postgres"; reader_cn = "qualification-replica";
        reader_ca_spki; evidence = String.make 96 'e' } in
    let approve declaration = ok (A.approve ~expected:(ok (A.fingerprint declaration)) declaration) in
    let generation = ok (O.generation ~sequence:1L ~bundle ~sha384) in
    let uri = Uri.with_query' (Uri.of_string "postgresql:///")
        ["host", writer_socket; "port", "55432"; "user", "fw_fence_writer"; "dbname", "postgres"]
      |> Uri.to_string in
    let config = ok (P.Config.runtime ~uri ~max_connections:1 ()) in
    let table = Q.table "fw_fence_marker" and body_type = S.text ~max_bytes:32 () in
    let id = Q.column table "id" S.int64 and body = Q.column table "body" body_type in
    let insert = Q.insert table ~params:(S.pair (S.scalar S.int64) (S.scalar body_type))
        [Q.set id (Q.left (Q.param S.int64)); Q.set body (Q.right (S.scalar S.int64) (Q.param body_type))]
        ~returning:(Q.field id) in
    let select = Q.Read.find table ~params:(S.scalar S.int64) (Q.field body)
        ~where:(Q.equal id (Q.param S.int64)) in
    let stdenv = (env :> Caqti_eio.stdenv) in
    let result = P.with_pool ~stdenv config (fun writer ->
      if P.use writer (fun session -> R.check_standby_system session ~expected:system_identifier)
         <> Error E.Invalid_config then exit 8;
      let result = A.with_reader env ~helper ~socket_parent:reader_socket ~profile:(approve lookup) ~revoked_through:0L
          (fun standby ->
             ignore (ok (A.activate standby generation));
             let router = ok (A.read_router ~primary:writer ~standby) in
             let fenced = ok (U.approve_fences (P.unit_of_work writer) ~router ~system_identifier
                                ~timeline:(Int64.of_string timeline)) in
             print_endline "fence-ready";
             await "write";
             let id, fence =
               match ok (U.run_fenced fenced (fun work ->
                   P.in_work ~pool:writer work (fun session -> P.find session insert (701L, "fenced-bridge")))) with
               | R.Fenced (701L, fence) -> 701L, fence
               | _ -> exit 4 in
             print_endline "fence-written";
             await "read-lag";
             if U.find_opt_after fenced fence select id <> Error R.Fence_lag then exit 5;
             print_endline "fence-lag";
             await "read-caught-up";
             if U.find_opt_after fenced fence select id <> Ok (Some "fenced-bridge") then exit 6;
             if R.find_opt ~consistency:May_lag router select id <> Ok (Some "fenced-bridge") then exit 6) in
      match result with
      | Ok ((), O.Clean) ->
          let wrong = if system_identifier = "1" then "2" else "1" in
          let profile = approve {lookup with system_identifier=wrong} in
          (match A.with_reader env ~helper ~socket_parent:reader_socket ~profile ~revoked_through:0L
             (fun standby ->
                ignore (ok (A.activate standby generation));
                let router = ok (A.read_router ~primary:writer ~standby) in
                R.find_opt ~consistency:May_lag router select 701L) with
           | Ok (Error E.Invalid_config, O.Clean) -> print_endline "fence-caught-up"; Ok ()
           | _ -> exit 9)
      | _ -> exit 7) in
    ignore (ok result)
  | _ -> exit 2
