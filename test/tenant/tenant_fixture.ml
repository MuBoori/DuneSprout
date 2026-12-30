open Framework_db
module T = Postgres.Tenant
module L = Schema.Tenant_v1
module N = Tenant_notes
module Q = Query
module S = Sql_type

let extra = Q.table "tenant_attachments"
let id = Q.column extra "id" S.int64
let tenant = Q.column extra "tenant_id" S.int64
let note_id = Q.column extra "note_id" S.int64
let label_type = S.text ~max_bytes:32 ()
let label = Q.column extra "label" label_type
let metadata_type = S.jsonb ~max_bytes:128 ()
let metadata = Q.column extra "metadata" metadata_type
let extra_layout = L.layout ~id ~tenant ~insert:[L.Field note_id;L.Field label;L.Field metadata]
  ~update:[L.Field label]
let print_sql actions = List.iter (fun action -> print_endline (Schema.sql action ^ ";")) actions

let row_table = L.table N.layout
let note = Q.column row_table "id" S.int64
let tenant_col = Q.column row_table "tenant_id" S.int64
let body_type = S.text ~max_bytes:1024 ()
let body_col = Q.column row_table "body" body_type
let n = S.scalar S.int64
let owned column = Q.equal column (Q.left (Q.param S.int64))
let pages key tenant_column = Q.Keyset.select ~params:(S.pair n S.unit)
    (Q.field key) ~where:(owned tenant_column) ~sort:tenant_column ~tie:(Q.Key.identity key)
    ~direction:Ascending ~size:1
let related inner = Q.Read.select_related ~presence:Exists ~outer:note ~inner
    ~params:(S.pair n n) (Q.field note) ~where:(owned tenant_col)
    ~inner_where:(Q.equal inner (Q.right n (Q.param S.int64))) ~order_by:[Q.asc note] ~limit:4
let join ~cross =
  let build left_on right_on inner =
    Q.Read.left_join ~params:(S.pair n n) ~left_on ~right_on
      (Q.field note) (Q.field inner) ~left_where:(owned tenant_col)
      ~right_where:(Q.equal inner (Q.right n (Q.param S.int64)))
      ~order_by:[Q.Read.Left (Q.asc note)] ~limit:4 in
  let note_key = Q.column row_table "note_key" (S.text ~max_bytes:64 ()) in
  if cross then build note note_id note_id else build note_key note_key note
let lengths = Q.Read.select_expressions row_table ~params:(S.pair n S.unit)
  (Q.Expression.field ~alias:"id" (Q.Expression.char_length (Q.Expression.column body_col)))
  ~where:(owned tenant_col) ~order_by:[Q.asc note] ~limit:4
let union_cross =
  let first = Q.Read.branch row_table (Q.field note)
    ~where:(Q.and_ (owned tenant_col) (Q.equal note (Q.right n (Q.param S.int64))))
    ~order_by:[] ~limit:4 in
  let other = Q.Read.branch extra (Q.field id) ~where:(owned tenant) ~order_by:[] ~limit:4 in
  Q.Read.union_all ~params:(S.pair n n) ~order_by:[Q.Read.Asc 1] ~limit:8 [first;other]
let union_same =
  let selection () = Q.Read.branch row_table (Q.field note)
    ~where:(Q.and_ (owned tenant_col) (Q.equal note (Q.right n (Q.param S.int64))))
    ~order_by:[] ~limit:4 in
  Q.Read.union_all ~params:(S.pair n n) ~order_by:[Q.Read.Asc 1] ~limit:8 [selection ();selection ()]
let note_pages = pages note tenant_col
let attachment_pages = pages id tenant
let offset_layout key actor = Q.Pagination.select ~params:(S.pair n S.unit)
    (Q.field key) ~where:(owned actor) ~sort:actor ~tie:(Q.Key.identity key) ~direction:Ascending
let note_offsets = offset_layout note tenant_col
let attachment_offsets = offset_layout id tenant
let first_offset = Result.get_ok (Q.Pagination.request ~page:1 ~per_page:1)
let list table column = Q.select table ~params:(S.pair n S.unit)
    (Q.field column) ~where:(owned column) ~order_by:[] ~limit:10
let edit = Q.update row_table ~params:(S.pair n (S.pair n (S.scalar body_type)))
    [Q.set body_col (Q.right n (Q.right n (Q.param body_type)))]
    ~where:(Q.and_ (owned tenant_col) (Q.equal note (Q.right n (Q.left (Q.param S.int64)))))
let attach_params = S.pair n (S.pair n (S.scalar label_type))
let attach_fields =
    [Q.set tenant (Q.left (Q.param S.int64)); Q.set note_id (Q.right n (Q.left (Q.param S.int64)));
     Q.set label (Q.right n (Q.right n (Q.param label_type)))]
let attach = Q.insert extra ~params:attach_params attach_fields ~returning:(Q.field id)
let attach_batch = Q.insert_batch extra ~params:attach_params attach_fields
let mismatched_attach_batch =
  let wide = S.text ~max_bytes:2048 () in
  let col = Q.column extra "label" wide in
  Q.insert_batch extra ~params:(S.pair n (S.pair n (S.scalar wide)))
    [Q.set tenant (Q.left (Q.param S.int64)); Q.set note_id (Q.right n (Q.left (Q.param S.int64)));
     Q.set col (Q.right n (Q.right n (Q.param wide)))]
let attach_json = Q.insert extra
  ~params:(S.pair n (S.pair n (S.pair (S.scalar label_type) (S.scalar metadata_type))))
  [Q.set tenant (Q.left (Q.param S.int64)); Q.set note_id (Q.right n (Q.left (Q.param S.int64)));
   Q.set label (Q.right n (Q.right n (Q.left (Q.param label_type))));
   Q.set metadata (Q.right n (Q.right n (Q.right (S.scalar label_type) (Q.param metadata_type))))]
  ~returning:(Q.field id)
let json_rows = Q.Read.select extra ~params:(S.pair n (S.scalar metadata_type)) (Q.field label)
  ~where:(Q.and_ (owned tenant)
    (Q.Jsonb.contains (Q.Jsonb.required metadata) (Q.right n (Q.param metadata_type))))
  ~order_by:[Q.asc id] ~limit:10
let label_search = Q.Full_text.required ~config:Simple label
let search_labels = Q.select extra ~params:(S.pair n (S.scalar label_type)) (Q.field label)
  ~where:(Q.and_ (owned tenant)
    (Q.Full_text.matches label_search ~mode:All_words (Q.right n (Q.param label_type))))
  ~order_by:[Q.asc id] ~limit:10
let notes_upsert ~mode =
  let key_type = S.text ~max_bytes:64 () in
  let key = Q.column row_table "note_key" key_type in
  let fields = [Q.set tenant_col (Q.left (Q.param S.int64));
    Q.set key (Q.right n (Q.left (Q.param key_type)));
    Q.set body_col (Q.right n (Q.right (S.scalar key_type) (Q.param body_type)))] in
  let conflict,update = match mode with
    | "scoped" -> [Q.Upsert.Field tenant_col; Q.Upsert.Field key], [Q.Upsert.Field body_col]
    | "over-granted" -> [Q.Upsert.Field tenant_col; Q.Upsert.Field body_col], [Q.Upsert.Field key]
    | _ -> [Q.Upsert.Field key], [Q.Upsert.Field body_col] in
  Q.upsert_batch row_table ~params:(S.pair n (S.pair (S.scalar key_type) (S.scalar body_type)))
    ~conflict ~update fields
let notes_batch_update =
  Q.update_batch (Q.Key.identity note) ~params:(S.scalar body_type)
    [Q.set body_col (Q.param body_type)]
let notes_batch_forbidden =
  let key_type = S.text ~max_bytes:64 () in
  let label = Q.column row_table "note_key" key_type in
  Q.update_batch (Q.Key.identity note) ~params:(S.scalar key_type) [Q.set label (Q.param key_type)]
let notes_batch_delete = Q.delete_batch (Q.Key.identity note)
let wrong_batch_delete = Q.delete_batch (Q.Key.identity tenant_col)
let batch_ids value = String.split_on_char ',' value |> List.map Int64.of_string
let partition_table = Q.table "tenant_partitioned_notes"
let partition_id = Q.column partition_table "id" S.int64
let partition_tenant = Q.column partition_table "tenant_id" S.int64
let partition_body = Q.column partition_table "body" body_type
let partition_layout = L.partitioned_layout ~id:partition_id ~tenant:partition_tenant
  ~insert:[L.Field partition_body] ~update:[L.Field partition_body]
let ordinary_partition_layout = L.layout ~id:partition_id ~tenant:partition_tenant
  ~insert:[L.Field partition_body] ~update:[L.Field partition_body]
let partition_key = Q.Key.identity partition_id
let partition_update = Q.update_batch ~target:`Partitioned_parent partition_key ~params:(S.scalar body_type)
  [Q.set partition_body (Q.param body_type)]
let partition_delete = Q.delete_batch ~target:`Partitioned_parent partition_key
let ordinary_partition_delete = Q.delete_batch partition_key
let ( let* ) = Result.bind
let encode row = Printf.sprintf "%Ld,%s,%s" row.N.id row.key row.body
let show = function Ok s -> s | Error Error.Unsafe_role -> "unsafe" | Error Error.Invalid_config -> "invalid"
  | Error Error.Conflict -> "conflict" | Error Error.Closed -> "closed" | Error Error.Rollback_only -> "rollback_only"
  | Error e -> "error " ^ Error.message e

let serve login expected = Eio_main.run @@ fun env ->
  let config = Result.get_ok (Postgres.Config.local_runtime ~user:login ~uri:(Sys.getenv "TENANT_FIXTURE_URI") ()) in
  Result.get_ok (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let* repo = N.bind ~pool ~login ~tenant_id:expected in
    let* binding = T.bind ~pool ~login ~tenant_id:expected N.layout in
    let* attachments = T.bind ~pool ~login ~tenant_id:expected extra_layout in
    let run f = T.run binding f in
    let command = function
      | ["work-controls"] ->
          let module U = Postgres.Unit_of_work in
          let manager = Postgres.unit_of_work pool in
          let* escaped = U.run manager (fun work -> Ok (N.in_work repo work)) in
          assert (N.list escaped = Error Error.Closed);
          let* wrong_tenant = T.bind ~pool ~login ~tenant_id:(Int64.succ expected) N.layout in
          let rejected = U.run manager (fun work ->
            let* _ = N.create (N.in_work repo work) ~key:"rolled-back" ~body:"provisional" in
            assert (Postgres.Work.with_tenant wrong_tenant work (fun _ -> failwith "wrong tenant")
                    = Error Error.Unsafe_role);
            Ok ()) in
          assert (rejected = Error Error.Rollback_only);
          let* () = Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun other ->
            let* foreign = N.bind ~pool:other ~login ~tenant_id:expected in
            let rejected = U.run manager (fun work ->
              assert (N.list (N.in_work foreign work) = Error Error.Closed);
              Ok ()) in
            assert (rejected = Error Error.Rollback_only);
            Ok ()) in
          let rejected = U.run manager (fun work ->
            Eio.Switch.run (fun sw -> Eio.Fiber.fork ~sw (fun () ->
              assert (N.list (N.in_work repo work) = Error Error.Concurrent_use)));
            Ok ()) in
          assert (rejected = Error Error.Rollback_only);
          let* () = U.run manager (fun work ->
            let* access = Postgres.Work.with_tenant binding work (fun access ->
              assert (Eio_unix.run_in_systhread (fun () -> T.collect access (Q.Adapter.read_statement lengths) ()) = Error Error.Closed);
              Eio.Switch.run (fun sw -> Eio.Fiber.fork ~sw (fun () ->
                assert (T.collect access (Q.Adapter.read_statement lengths) () = Error Error.Closed)));
              Ok access) in
            assert (T.collect access (Q.Adapter.read_statement lengths) () = Error Error.Closed);
            Ok ()) in
          let rejected = U.run manager (fun work ->
            let* _ = N.create (N.in_work repo work) ~key:"off-thread" ~body:"provisional" in
            let foreign = Eio_unix.run_in_systhread (fun () -> N.list (N.in_work repo work)) in
            assert (foreign = Error Error.Concurrent_use);
            Ok ()) in
          assert (rejected = Error Error.Rollback_only);
          Ok "ok"
      | ["admit-only"] -> run (fun _ -> Ok "admitted")
      | ["hold-definition"] -> run (fun access ->
          print_endline "authorized";
          assert (read_line () = "finish");
          let* _ = T.collect access (list row_table tenant_col) () in
          Ok "read")
      | ["hold-enlisted-definition"] -> Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
          let* () = Postgres.Work.with_tenant binding work (fun _ -> Ok ()) in
          print_endline "authorized";
          assert (read_line () = "finish");
          Error Error.Conflict)
      | ["hold-enlisted"] -> Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
          let* _ = N.list (N.in_work repo work) in
          print_endline "joined";
          assert (read_line () = "finish");
          Ok "committed")
      | ["fenced-edit";system;timeline;key;body] ->
          let manager = Postgres.unit_of_work pool in
          let unused : Postgres.Read_router.source = {use = (fun _ -> failwith "unexpected reader checkout")} in
          let router = Postgres.Read_router.create_with_sources ~primary:unused ~standby:unused in
          let* fenced = Postgres.Unit_of_work.approve_fences manager ~router
              ~system_identifier:system ~timeline:(Int64.of_string timeline) in
          let* result = Postgres.Unit_of_work.run_fenced fenced (fun work ->
              let repo = N.in_work repo work in
              let* row = N.create repo ~key ~body in
              let* changed = N.update repo row.id ~body:(body ^ "-updated") in
              assert changed;
              N.find repo row.id) in
          (match result with
           | Postgres.Read_router.Fenced (Some row, _) -> Ok row.body
           | _ -> failwith "tenant write did not produce a fence")
      | ["login-mismatch"] ->
          Result.map (fun _ -> "unexpected") (T.bind ~pool ~login:"other_login" ~tenant_id:expected N.layout)
      | ["generic-pool"] ->
          let* cfg = Postgres.Config.runtime ~uri:(Sys.getenv "TENANT_FIXTURE_URI") () in
          Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun generic ->
            Result.map (fun _ -> "unexpected") (T.bind ~pool:generic ~login ~tenant_id:expected N.layout))
      | [("related-same" | "related-cross") as operation; requested] -> run (fun access ->
          let query = related (if operation="related-same" then note else note_id) in
          Result.map (fun rows -> String.concat "," (List.map Int64.to_string rows))
            (T.collect access (Q.Adapter.read_statement query) (Int64.of_string requested)))
      | [("join-same" | "join-cross") as operation; requested] -> run (fun access ->
          let query = join ~cross:(operation="join-cross") in
          Result.map (fun rows -> String.concat "," (List.map (fun (left,right) ->
            Int64.to_string left ^ ":" ^ Option.fold ~none:"-" ~some:Int64.to_string right) rows))
            (T.collect access (Q.Adapter.read_statement query) (Int64.of_string requested)))
      | [("union-same" | "union-cross") as operation; requested] -> run (fun access ->
          let query = if operation="union-same" then union_same else union_cross in
          Result.map (fun rows -> String.concat "," (List.map Int64.to_string rows))
            (T.collect access (Q.Adapter.read_statement query) (Int64.of_string requested)))
      | ["lengths"] -> run (fun access ->
          Result.map (fun rows -> String.concat "," (List.map string_of_int rows))
            (T.collect access (Q.Adapter.read_statement lengths) ()))
      | ["list"] -> Result.map (fun rows -> "rows " ^ String.concat "|" (List.map encode rows)) (N.list repo)
      | ["page"] -> run (fun access ->
          let* result = T.page access note_pages () in
          Ok (String.concat "," (List.map Int64.to_string result.items)))
      | ["offset"] -> run (fun access ->
          let* counted = T.paginate access note_offsets () first_offset in
          let* simple = T.simple_paginate access note_offsets () first_offset in
          assert (counted.page = simple);
          Ok (Int64.to_string counted.total ^ "/" ^ String.concat "," (List.map Int64.to_string simple.items)))
      | ["cross-offset"] -> run (fun access ->
          assert (T.paginate access attachment_offsets () first_offset = Error Error.Invalid_config);
          Ok "unexpected")
      | ["find";id] -> Result.map (Option.fold ~none:"none" ~some:encode) (N.find repo (Int64.of_string id))
      | ["create";key;body] -> Result.map encode (N.create repo ~key ~body)
      | ["update";id;body] -> Result.map string_of_bool (N.update repo (Int64.of_string id) ~body)
      | ["remove";id] -> Result.map string_of_bool (N.remove repo (Int64.of_string id))
      | ["partition-update";ids;body] ->
          let* binding = T.bind ~pool ~login ~tenant_id:expected partition_layout in
          T.run binding (fun access ->
            Result.map string_of_int (T.update_batch access partition_update (batch_ids ids) body))
      | ["partition-delete";mode;ids] ->
          let layout = if mode="ordinary-layout" then ordinary_partition_layout else partition_layout in
          let batch = if mode="ordinary-batch" then ordinary_partition_delete else partition_delete in
          let* binding = T.bind ~pool ~login ~tenant_id:expected layout in
          T.run binding (fun access -> Result.map string_of_int (T.delete_batch access batch (batch_ids ids)))
      | ["batch-update";ids;body] -> run (fun access ->
          Result.map string_of_int (T.update_batch access notes_batch_update (batch_ids ids) body))
      | ["batch-update-forbidden";ids;label] -> run (fun access ->
          Result.map string_of_int (T.update_batch access notes_batch_forbidden (batch_ids ids) label))
      | ["batch-delete";mode;ids] -> run (fun access ->
          let batch = if mode="id" then notes_batch_delete else wrong_batch_delete in
          Result.map string_of_int (T.delete_batch access batch (batch_ids ids)))
      | ["upsert";mode;existing;fresh] -> run (fun access ->
          Result.map string_of_int
            (T.upsert_batch access (notes_upsert ~mode) ["shared",existing; "upsert-fresh",fresh]))
      | ["batch-layout-rollback"] -> T.run attachments (fun a ->
          let* _ = T.insert_batch a attach_batch [1L,"layout-rollback"] in
          assert (T.insert_batch a mismatched_attach_batch [] = Error Error.Invalid_config);
          Ok "swallowed")
      | ["batch-layout"] -> T.run attachments (fun a ->
          Result.map string_of_int (T.insert_batch a mismatched_attach_batch [1L,"layout-mismatch"]))
      | ["attach-batch";first;second] -> T.run attachments (fun a ->
          Result.map string_of_int (T.insert_batch a attach_batch
            [Int64.of_string first,"batch-first"; Int64.of_string second,"batch-second"]))
      | ["attach";target;label] -> T.run attachments (fun a ->
          Result.map (fun _ -> "attached") (T.find a attach (Int64.of_string target,label)))
      | ["attach-json";target;label;text] -> T.run attachments (fun a ->
          let* doc = Jsonb.of_string text in
          Result.map (fun _ -> "attached") (T.find a attach_json (Int64.of_string target,(label,doc))))
      | ["search";text] -> T.run attachments (fun a ->
          Result.map (String.concat ",") (T.collect a search_labels text))
      | ["json";text] -> T.run attachments (fun a ->
          let* doc = Jsonb.of_string text in
          Result.map (String.concat ",") (T.collect a (Q.Adapter.read_statement json_rows) doc))
      | ["hold";id;body] -> run (fun access ->
          let* count = T.exec access edit (Int64.of_string id,body) in
          print_endline "holding";
          if read_line () <> "finish" then failwith "unexpected hold command";
          Ok (string_of_int count))
      | ["cross";id] -> run (fun access ->
          let* _ = T.exec access edit (Int64.of_string id,"provisional") in
          assert (T.collect access (list extra tenant) () = Error Error.Invalid_config);
          Ok "unexpected")
      | ["cross-page"] -> run (fun access ->
          assert (T.page access attachment_pages () = Error Error.Invalid_config);
          Ok "unexpected")
      | ["escape"] ->
          let* access = run (fun access -> Ok access) in
          Result.map (fun _ -> "unexpected") (T.collect access (list row_table tenant_col) ())
      | ["sibling"] -> run (fun access ->
          let result = Eio.Switch.run (fun sw ->
            Eio.Promise.await_exn (Eio.Fiber.fork_promise ~sw (fun () -> T.collect access (list row_table tenant_col) ()))) in
          match result with Error Error.Closed -> Ok "closed" | _ -> Ok "unexpected")
      | _ -> failwith "invalid fixture command" in
    print_endline "ready";
    let rec loop () = match read_line () with
      | "quit" | exception End_of_file -> Ok ()
      | line -> print_endline (show (command (String.split_on_char ' ' line))); loop () in
    loop ()))

let migrate_prior () = Eio_main.run @@ fun env ->
  let module M = Framework_migrate.Migration in
  let prior = M.entries Demo_data.App_migrations.manifest
    |> List.filter (fun migration -> String.compare (M.version migration) "20261204050000" < 0)
    |> M.manifest in
  let config = Result.get_ok (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  ignore (Result.get_ok (Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv) config prior))

let cross_tenant_cursor () = Eio_main.run @@ fun env ->
  let with_binding setting login expected f =
    let* config = Postgres.Config.local_runtime ~user:login ~uri:(Sys.getenv setting) () in
    Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      let* binding = T.bind ~pool ~login ~tenant_id:expected N.layout in
      f pool binding)
  in
  let module K = Portable_keyset in
  let module C = Framework_crypto in
  Result.get_ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    let* id = C.Key_id.make "tenant-test" in
    let* key = C.Encryption.generate_key runtime K.purpose ~id in
    Fun.protect ~finally:(fun () -> C.Encryption.destroy_key key) (fun () ->
      let* keys = C.Encryption.keyring ~current:key ~previous:[] in
      let service = Result.get_ok (K.create ~runtime ~keys ~clock:(Eio.Stdenv.clock env)
        ~dataset:"same-generation" ~ttl_seconds:300) in
      let route = Result.get_ok (Framework_core.Safe_url.of_string "/notes") in
      let private_reader binding = Result.get_ok (K.tenant service ~binding ~route ~version:1 note_pages) in
      Result.get_ok (with_binding "FIRST_TENANT_URI" "tenant_alpha" 1L (fun pool first ->
        with_binding "SECOND_TENANT_URI" "tenant_beta" 2L (fun _ second ->
          let* page = T.run first (fun a -> T.page a note_pages ()) in
          let after = Option.get page.next in
          let* own = T.run second (fun a -> T.page a note_pages ()) in
          assert (own.items = [2L]);
          assert (T.run second (fun a -> T.page ~after a note_pages ()) = Error Error.Invalid_data);
          let* remaining = T.run first (fun a -> T.page ~after a note_pages ()) in
          assert (List.length remaining.items = 1 && remaining.next = None);
          let* head = T.run first (fun a -> T.navigate a note_pages ()) in
          let* tail = T.run first (fun a -> T.navigate ~cursor:(Option.get head.following) a note_pages ()) in
          let previous = Option.get tail.previous in
          assert (T.run second (fun a -> T.navigate ~cursor:previous a note_pages ()) = Error Error.Invalid_data);
          let* back = T.run first (fun a -> T.navigate ~cursor:previous a note_pages ()) in
          assert (back.rows = page.items && back.previous = None);
          let a = private_reader first and b = private_reader second in
          let public = Result.get_ok (K.public service ~pool ~route ~version:1 note_pages) in
          let token reader params = Option.get (Result.get_ok (K.page reader params ())).next in
          let after = token a () in
          assert ((Result.get_ok (K.page a () ~after ())).items = remaining.items);
          assert (K.page b () ~after () = Error K.Invalid_cursor);
          let tail = Result.get_ok (K.navigate a () ~cursor:after ()) in
          let before = Option.get tail.previous in
          let reached = Result.get_ok (K.navigate a () ~cursor:before ()) in
          assert (reached.items = page.items && reached.previous = None && Option.is_some reached.next);
          assert (K.navigate b () ~cursor:before () = Error K.Invalid_cursor);
          assert (K.navigate public (1L,()) ~cursor:before () = Error K.Invalid_cursor);
          let* () = with_binding "PEER_TENANT_URI" "tenant_peer" 1L (fun _ peer ->
            let peer = private_reader peer in
            assert ((Result.get_ok (K.page peer () ())).items = page.items);
            assert (K.page peer () ~after () = Error K.Invalid_cursor);
            assert (K.navigate peer () ~cursor:before () = Error K.Invalid_cursor);
            Ok ()) in
          assert (K.page public (1L,()) ~after () = Error K.Invalid_cursor);
          assert (K.page a () ~after:(token public (1L,())) () = Error K.Invalid_cursor);
          print_endline "ready-to-revoke";
          assert (read_line () = "revoked");
          assert (K.page a () ~after () = Error (K.Database Error.Unsafe_role));
          assert (K.navigate a () ~cursor:before () = Error (K.Database Error.Unsafe_role));
          Ok ())));
      Ok ())))

let portable_cursor ~navigation key_path = Eio_main.run @@ fun env ->
  let module K = Portable_keyset in
  let module C = Framework_crypto in
  let material = Bytes.of_string (In_channel.with_open_bin key_path In_channel.input_all) in
  let token = read_line () in
  let after = if token = "" then None else Some (Result.get_ok (Framework_core.Cursor_token.of_string token)) in
  Result.get_ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    let* key_id = C.Key_id.make "tenant-reprovision-test" in
    let loaded = Fun.protect ~finally:(fun () -> Bytes.fill material 0 (Bytes.length material) '\000')
      (fun () -> Framework_crypto_bootstrap.Provisioning.encryption_key_of_master runtime K.purpose ~id:key_id material) in
    let* key = loaded in
    Fun.protect ~finally:(fun () -> C.Encryption.destroy_key key) (fun () ->
      let* keys = C.Encryption.keyring ~current:key ~previous:[] in
      let service = Result.get_ok (K.create ~runtime ~keys ~clock:(Eio.Stdenv.clock env)
        ~dataset:"tenant-reprovision" ~ttl_seconds:300) in
      let route = Result.get_ok (Framework_core.Safe_url.of_string "/notes") in
      let config = Result.get_ok (Postgres.Config.local_runtime ~user:"tenant_alpha"
        ~uri:(Sys.getenv "TENANT_FIXTURE_URI") ()) in
      Result.get_ok (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
        let* binding = T.bind ~pool ~login:"tenant_alpha" ~tenant_id:1L N.layout in
        let reader = Result.get_ok (K.tenant service ~binding ~route ~version:1 note_pages) in
        let token value = Option.value ~default:"none" (Option.map Framework_core.Cursor_token.to_string value) in
        let result =
          if navigation then
            Result.map (fun (page : _ K.window) -> token page.previous ^ " " ^ token page.next)
              (K.navigate reader () ?cursor:after ())
          else Result.map (fun (page : _ K.page) ->
            match page.next with None -> "last" | Some next -> Framework_core.Cursor_token.to_string next)
            (K.page reader () ?after ()) in
        (match result with
         | Error K.Invalid_cursor -> print_endline "invalid"
         | Error (K.Database Error.Unsafe_role) -> print_endline "unsafe"
         | Error _ -> failwith "unexpected portable cursor failure"
         | Ok summary -> print_endline summary);
        Ok ()));
      Ok ())))

let () = match Array.to_list Sys.argv with
  | [_;"cross-tenant-cursor"] -> cross_tenant_cursor ()
  | [_;"portable-cursor";key_path] -> portable_cursor ~navigation:false key_path
  | [_;"portable-navigation";key_path] -> portable_cursor ~navigation:true key_path
  | [_;"migrate-prior"] -> migrate_prior ()
  | [_;"declarations"] ->
      let rejects f = match f () with
        | _ -> failwith "unsafe layout accepted" | exception Invalid_argument _ -> () in
      List.iter (fun login -> rejects (fun () -> L.grants ~login N.layout)) ["public";"pg_monitor";"bad role"];
      rejects (fun () -> L.layout ~id ~tenant:note ~insert:[] ~update:[]);
      rejects (fun () -> L.layout ~id ~tenant ~insert:[L.Field tenant] ~update:[]);
      rejects (fun () -> L.layout ~id ~tenant ~insert:[L.Field label;L.Field label] ~update:[]);
      rejects (fun () -> L.unique extra_layout ~name:"bad" [L.Field note]);
      let registry = Q.table "fw_tenant_bindings" in
      rejects (fun () -> L.layout ~id:(Q.column registry "id" S.int64)
        ~tenant:(Q.column registry "tenant_id" S.int64) ~insert:[] ~update:[])
  | [_;"extra"] -> print_sql ([Schema.create_table extra [Schema.key_column (Q.Key.identity id);
      L.tenant_reference tenant; Schema.column "note_id" S.int64; Schema.column "label" label_type;
      Schema.Default.column metadata (Result.get_ok (Jsonb.of_string "{}"))];
      Schema.Full_text_index.add (Schema.Full_text_index.make ~name:"attachment_label_search" label_search);
      L.unique extra_layout ~name:"attachment_tenant_label_idx" [L.Field label]] @
      L.protect extra_layout @ [L.reference ~child:extra_layout ~column:note_id ~parent:N.layout])
  | [_;"partition-protect"] -> print_sql (L.protect partition_layout)
  | [_;"grants";login] -> print_sql
      (L.grants ~login N.layout @ L.grants ~login extra_layout @ L.grants ~login partition_layout)
  | [_;"serve";login;tenant] -> serve login (Int64.of_string tenant)
  | _ -> failwith "invalid fixture command"
