(* postgres-02 container-hosts probe, run in the app container (172.30.249.12).

   Host A's primary is reached only through its co-located Unix socket volume
   (/fence-writer) by dedicated peer-mapped logins; Host B's recovering standby
   is reached only through the v5 PQ TLS reader (Standby_reader). The router is
   the trusted composition [Standby_reader.read_router ~primary ~standby].

   route  : R1 and R2. A write through fw_route_writer while Host B's replay is
            paused: Fresh (Host A) sees it, May_lag (Host B) does not; after
            replay May_lag sees it. The primary reader cannot write.
   loss   : R8. One Fresh and one May_lag read, each reported, with no retry.
   fresh  : R3 and R4. The standby reader is activated (its pool holds one admitted
            session on Host B) and reported as "fresh activated"; after the line
            "read", one Fresh read of one key through the router, reported as
            some/none/error class. A router that also read the standby for Fresh
            would leave a session or statement on Host B after the activation.
   lag    : R4. The same, with one May_lag read.
   commit : R3. One write transaction through a socket gate that withholds the
            COMMIT acknowledgement; the result must be Commit_unknown after one
            callback.
   tenant : R5. Kit tenant writes for tenant 1 through fw_fence_writer, foreign
            rows, a refused second tenant and a revocation during a unit. *)

module O = Framework_db_pq_operator
module A = O.Standby_reader
module P = Framework_db.Postgres
module R = P.Read_router
module U = P.Unit_of_work
module Q = Framework_db.Query
module S = Framework_db.Sql_type
module E = Framework_db.Error
module Notes = Tenant_notes

let ok = function Ok value -> value | Error _ -> exit 2
let await expected = if read_line () <> expected then exit 3
let require condition = if not condition then exit 4
let say = print_endline

let table = Q.table "fw_route_marker"
let body_type = S.text ~max_bytes:32 ()
let id = Q.column table "id" S.int64
let body = Q.column table "body" body_type
let insert = Q.insert table ~params:(S.pair (S.scalar S.int64) (S.scalar body_type))
    [Q.set id (Q.left (Q.param S.int64)); Q.set body (Q.right (S.scalar S.int64) (Q.param body_type))]
    ~returning:(Q.field id)
let select = Q.Read.find table ~params:(S.scalar S.int64) (Q.field body) ~where:(Q.equal id (Q.param S.int64))

let local_pool env ~socket ~user f =
  let uri = Uri.with_query' (Uri.of_string "postgresql:///")
      ["host", socket; "port", "55432"; "user", user; "dbname", "postgres"] |> Uri.to_string in
  let config = ok (P.Config.local_runtime ~user ~uri ()) in
  P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config f

let outcome name = function
  | Ok _ -> say (name ^ " ok")
  | Error _ -> say (name ^ " error")

let error_name = function
  | E.Database -> "database"
  | E.Unsafe_role -> "unsafe-role"
  | E.Closed -> "closed"
  | E.Timeout -> "timeout"
  | E.Invalid_config -> "invalid-config"
  | _ -> "other"

type common = {
  system_identifier : string; server_ca_spki : string; reader_ca_spki : string;
  bundle : string; sha384 : string; helper : string; reader_socket : string; writer_socket : string }

let with_standby env c f =
  let lookup : A.declaration =
    { standby_host = String.make 32 '2'; app_host = String.make 32 '3';
      standby_address = "172.30.249.11"; app_address = "172.30.249.12"; port = 5432;
      system_identifier = c.system_identifier; server_dns = "standby-reader.db.test";
      server_ca_spki = c.server_ca_spki; reader_role = "qualification_replica"; database = "postgres";
      reader_cn = "qualification-replica"; reader_ca_spki = c.reader_ca_spki; evidence = String.make 96 'e' } in
  let profile = ok (A.approve ~expected:(ok (A.fingerprint lookup)) lookup) in
  let generation = ok (O.generation ~sequence:1L ~bundle:c.bundle ~sha384:c.sha384) in
  A.with_reader env ~helper:c.helper ~socket_parent:c.reader_socket ~profile ~revoked_through:0L
    (fun standby -> f standby (A.activate standby generation))

let route env c =
  ignore (ok (local_pool env ~socket:c.writer_socket ~user:"fw_route_writer" (fun writer ->
    local_pool env ~socket:c.writer_socket ~user:"fw_primary_reader" (fun reader ->
      match with_standby env c (fun standby activated ->
          ignore (ok activated);
          let router = ok (A.read_router ~primary:reader ~standby) in
          if ok (P.use writer (fun s -> P.transaction s (fun () -> P.find s insert (801L, "routed")))) <> 801L
          then exit 5;
          say "route-written";
          await "paused";
          require (R.find_opt ~consistency:Fresh router select 801L = Ok (Some "routed"));
          say "route-fresh";
          await "fresh-observed";
          require (R.find_opt ~consistency:May_lag router select 801L = Ok None);
          say "route-lag-absent";
          await "replayed";
          require (R.find_opt ~consistency:May_lag router select 801L = Ok (Some "routed"));
          say "route-may-lag";
          await "lag-observed";
          require (Result.is_error (P.use reader (fun s -> P.find s insert (802L, "reader"))));
          say "route-reader-write-refused") with
      | Ok ((), O.Clean) -> Ok ()
      | _ -> exit 6))))

let loss env c =
  ignore (ok (local_pool env ~socket:c.writer_socket ~user:"fw_primary_reader" (fun reader ->
    match with_standby env c (fun standby activated ->
        outcome "activate" activated;
        match A.read_router ~primary:reader ~standby with
        | Error _ -> say "router error"
        | Ok router ->
            outcome "fresh" (R.find_opt ~consistency:Fresh router select 801L);
            outcome "may_lag" (R.find_opt ~consistency:May_lag router select 801L)) with
    | Ok ((), _) -> Ok ()
    | Error _ -> say "standby-scope error"; Ok ())))

let single env c consistency key =
  let name = match consistency with R.Fresh -> "fresh" | R.May_lag -> "lag" in
  ignore (ok (local_pool env ~socket:c.writer_socket ~user:"fw_primary_reader" (fun reader ->
    match with_standby env c (fun standby activated ->
        ignore (ok activated);
        let router = ok (A.read_router ~primary:reader ~standby) in
        say (name ^ " activated");
        await "read";
        match R.find_opt ~consistency router select key with
        | Ok (Some value) -> say (name ^ " some " ^ value)
        | Ok None -> say (name ^ " none")
        | Error error -> say (name ^ " error " ^ error_name error)) with
    | Ok ((), O.Clean) -> Ok ()
    | _ -> exit 6)))

let commit env gate_socket =
  ignore (ok (local_pool env ~socket:gate_socket ~user:"fw_route_writer" (fun writer ->
    let calls = ref 0 in
    let result = P.use writer (fun s -> P.transaction s (fun () ->
        incr calls; P.find s insert (803L, "unknown"))) in
    if result <> Error E.Commit_unknown then exit 5;
    if !calls <> 1 then exit 6;
    say "commit-unknown-one-callback";
    Ok ())))

let tenant env writer_socket =
  let login = "fw_fence_writer" in
  ignore (ok (local_pool env ~socket:writer_socket ~user:login (fun pool ->
    let notes = ok (Notes.bind ~pool ~login ~tenant_id:1L) in
    let note = ok (Notes.create notes ~key:"r5" ~body:"created") in
    require (Notes.update notes note.id ~body:"updated" = Ok true);
    require (Notes.find notes note.id = Ok (Some {note with body = "updated"}));
    require (Notes.remove notes note.id = Ok true);
    require (Notes.find notes note.id = Ok None);
    say "tenant-own-rows";
    require (Notes.find notes 1L = Ok None);
    require (Notes.update notes 1L ~body:"foreign write" = Ok false);
    require (Notes.remove notes 1L = Ok false);
    say "tenant-foreign-rows";
    (match Notes.bind ~pool ~login ~tenant_id:2L with
     | Error _ -> say "tenant-second-bind-refused"
     | Ok other ->
         require (Result.is_error (Notes.list other));
         say "tenant-second-use-refused");
    let result = U.run (P.unit_of_work pool) (fun work ->
        let scoped = Notes.in_work notes work in
        ignore (ok (Notes.create scoped ~key:"r5-unit" ~body:"in-unit"));
        say "tenant-in-unit";
        await "commit";
        Ok ()) in
    require (result = Ok ());
    say "tenant-unit-committed";
    await "next";
    (match Notes.create notes ~key:"r5-after" ~body:"after" with
     | Error E.Unsafe_role -> say "tenant-revoked-unsafe-role"
     | Error _ -> say "tenant-revoked-other-error"
     | Ok _ -> exit 5);
    Ok ())))

let () =
  match Array.to_list Sys.argv with
  | [_; "commit"; gate_socket] -> Eio_main.run (fun env -> commit env gate_socket)
  | [_; "tenant"; writer_socket] -> Eio_main.run (fun env -> tenant env writer_socket)
  | [_; ("fresh" | "lag") as mode; key; system_identifier; server_ca_spki; reader_ca_spki; bundle; sha384; helper;
     reader_socket; writer_socket] ->
      let c = {system_identifier; server_ca_spki; reader_ca_spki; bundle; sha384; helper; reader_socket;
               writer_socket} in
      let consistency = if mode = "fresh" then R.Fresh else R.May_lag in
      Eio_main.run (fun env -> single env c consistency (Int64.of_string key))
  | [_; mode; system_identifier; server_ca_spki; reader_ca_spki; bundle; sha384; helper; reader_socket;
     writer_socket] ->
      let c = {system_identifier; server_ca_spki; reader_ca_spki; bundle; sha384; helper; reader_socket;
               writer_socket} in
      Eio_main.run (fun env ->
          match mode with
          | "route" -> route env c
          | "loss" -> loss env c
          | _ -> exit 7)
  | _ -> exit 7
