open Framework_db
module Access = Framework_db_pq_operator.Standby_reader
module Operator = Framework_db_pq_operator
module Notes = Tenant_notes
module Standby = Notes.Standby

let writer = "fw_fence_writer"
let reader = "qualification_replica"
let checked = function Ok value -> value | Error _ -> exit 2
let await expected = if read_line () <> expected then exit 3
let require condition = if not condition then exit 4

let table = Query.table "demo_tenant_notes"
let identity = Query.column table "id" Sql_type.int64
let unscoped_read = Query.Read.find table ~params:(Sql_type.scalar Sql_type.int64) (Query.field identity)
    ~where:(Query.equal identity (Query.param Sql_type.int64))

let schema () =
  let layout = Notes.layout in
  let module T = Schema.Tenant_v1 in
  let tenant = Query.column table "tenant_id" Sql_type.int64 in
  let key = Query.column table "note_key" (Sql_type.text ~max_bytes:64 ()) in
  let actions = T.authority @ [Schema.create_table table [Schema.key_column (Query.Key.identity identity);
    T.tenant_reference tenant; Schema.column "note_key" (Sql_type.text ~max_bytes:64 ());
    Schema.column "body" (Sql_type.text ~max_bytes:1024 ())];
    T.unique layout ~name:"demo_tenant_note_key_idx" [T.Field key]] @ T.protect layout @ T.grants ~login:writer layout in
  List.iter (fun statement -> print_endline (Schema.sql statement ^ ";")) actions

let confirmed = function
  | Standby.Fenced (value,fence) -> value,fence
  | Standby.Committed_without_fence _ -> exit 5

let exercise env ~retained ~system_identifier ~timeline ~reader_oid ~server_ca_spki ~reader_ca_spki
    ~bundle ~sha384 ~helper ~reader_socket ~writer_socket =
  let declaration : Access.declaration =
    { standby_host=String.make 32 '2'; app_host=String.make 32 '3';
      standby_address="172.30.249.11"; app_address="172.30.249.12"; port=5432;
      system_identifier; server_dns="standby-reader.db.test"; server_ca_spki;
      reader_role=reader; database="postgres"; reader_cn="qualification-replica";
      reader_ca_spki; evidence=String.make 96 'e' } in
  let profile = checked (Access.approve ~expected:(checked (Access.fingerprint declaration)) declaration) in
  let sequence = if retained then 3L else 1L in
  let generation = checked (Operator.generation ~sequence ~bundle ~sha384) in
  let with_reader f =
    if retained then
      let module F = Access.Floor_store in
      let authority = checked (F.authority ~system_identifier:(Sys.getenv "FW_V5_FLOOR_SYSTEM")
        ~database_oid:(Int64.of_string (Sys.getenv "FW_V5_FLOOR_DATABASE_OID"))) in
      let floor_reader = checked (F.reader ~authority ~login:(Sys.getenv "FW_V5_FLOOR_LOGIN")
        ~uri:(Sys.getenv "FW_V5_FLOOR_URI")) in
      Access.with_retained_reader env ~helper ~socket_parent:reader_socket ~profile ~floor_reader f
    else Access.with_reader env ~helper ~socket_parent:reader_socket ~profile ~revoked_through:0L f in
  let uri = Uri.with_query' (Uri.of_string "postgresql:///")
      ["host",writer_socket; "port","55432"; "user",writer; "dbname","postgres"] |> Uri.to_string in
  let config = checked (Postgres.Config.local_runtime ~user:writer ~uri ()) in
  let stdenv = (env :> Caqti_eio.stdenv) in
  ignore (checked (Postgres.with_pool ~stdenv config (fun pool ->
    let writer = checked (Notes.bind ~pool ~login:writer ~tenant_id:1L) in
    let result = with_reader
        (fun standby ->
          ignore (checked (Access.activate standby generation));
          let approve ~reader ~system_identifier = Standby.approve ~writer ~reader ~system_identifier ~timeline in
          let scoped = checked (Access.bind_tenant standby ~login_oid:reader_oid ~tenant_id:1L Notes.layout) in
          let wrong = if system_identifier = "1" then "2" else "1" in
          require (approve ~reader:scoped ~system_identifier:wrong = Error Error.Invalid_config);
          let pair = checked (approve ~reader:scoped ~system_identifier) in
          if retained then (
            let note, fence = confirmed (checked (Standby.run_fenced pair (fun work ->
              Notes.create (Notes.in_work writer work) ~key:"retained" ~body:"retained-v5"))) in
            print_endline "tenant-retained-fenced";
            await "positive";
            require (Standby.find_after pair fence note.id = Ok (Some note));
            print_endline "tenant-retained-positive";
            await "held";
            let refused = Error (Standby.Read_failed Error.Closed) in
            require (Standby.find_after pair fence note.id = refused);
            print_endline "tenant-retained-withheld";
            await "reuse";
            require (Standby.find_after pair fence note.id = refused);
            require (Access.activate standby generation = Error Operator.Superseded);
            print_endline "tenant-retained-refused"
          ) else begin
          print_endline "tenant-v5-ready";
          await "write";
          let note, fence = confirmed (checked (Standby.run_fenced pair (fun work ->
              Notes.create (Notes.in_work writer work) ~key:"own" ~body:"private-v5"))) in
          print_endline "tenant-v5-written";
          await "lag";
          require (Standby.find_after pair fence note.id = Error Standby.Fence_lag);
          print_endline "tenant-v5-lag";
          await "read";
          let wrong_oid = Int64.logxor reader_oid 1L in
          let mismatch = checked (Access.bind_tenant standby ~login_oid:wrong_oid ~tenant_id:1L Notes.layout) in
          let mismatch = checked (approve ~reader:mismatch ~system_identifier) in
          let (), mismatch_fence = confirmed (checked (Standby.run_fenced mismatch (fun _ -> Ok ()))) in
          print_endline "tenant-v5-oid-fenced";
          await "oid";
          require (Standby.find_after mismatch mismatch_fence note.id = Error (Standby.Read_failed Error.Unsafe_role));
          print_endline "tenant-v5-oid-refused";
          await "valid";
          require (Standby.find_after pair fence note.id = Ok (Some note));
          require (Standby.find_after pair fence 1L = Ok None);
          require (Access.find_opt standby unscoped_read 1L = Ok None);
          print_endline "tenant-v5-caught-up";
          await "delegable";
          require (Standby.find_after pair fence note.id = Error (Standby.Read_failed Error.Unsafe_role));
          print_endline "tenant-v5-delegation-refused";
          await "restored";
          require (Standby.find_after pair fence note.id = Ok (Some note));
          print_endline "tenant-v5-grants-restored";
          await "revoked-binding";
          require (Standby.find_after pair fence note.id = Error (Standby.Read_failed Error.Unsafe_role));
          print_endline "tenant-v5-binding-refused";
          await "revoked-generation";
          ignore (checked (Access.revoke standby ~through:1L));
          require (Standby.find_after pair fence note.id = Error (Standby.Read_failed Error.Closed));
          print_endline "tenant-v5-generation-refused"
          end) in
    match result with Ok ((),Operator.Clean) -> Ok () | _ -> exit 6)))

let () = match Array.to_list Sys.argv with
  | [_;"schema"] -> schema ()
  | [_;system_identifier;timeline;reader_oid;server_ca_spki;reader_ca_spki;bundle;sha384;helper;reader_socket;writer_socket] ->
      Eio_main.run (fun env -> exercise env ~retained:false ~system_identifier ~timeline:(Int64.of_string timeline)
        ~reader_oid:(Int64.of_string reader_oid) ~server_ca_spki ~reader_ca_spki
        ~bundle ~sha384 ~helper ~reader_socket ~writer_socket)
  | [_;"retained";system_identifier;timeline;reader_oid;server_ca_spki;reader_ca_spki;bundle;sha384;helper;reader_socket;writer_socket] ->
      Eio_main.run (fun env -> exercise env ~retained:true ~system_identifier ~timeline:(Int64.of_string timeline)
        ~reader_oid:(Int64.of_string reader_oid) ~server_ca_spki ~reader_ca_spki
        ~bundle ~sha384 ~helper ~reader_socket ~writer_socket)
  | _ -> exit 7
