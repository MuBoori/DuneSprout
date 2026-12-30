open Framework_http_internal
open Framework_db
module A = Account_service
module R = A.Recipient
module B = A.Shared_tenant
module T = Postgres.Shared_tenant
module F = Account_service_fixture
let ( let* ) = Result.bind
let ok = function Ok value -> value | Error _ -> failwith "fixture setup"
let tenant = Int64.of_string Sys.argv.(2)
let local user key = ok (Postgres.Config.local_runtime ~user ~uri:(Sys.getenv key) ())
let action = Sys.argv.(1)
let parked () = print_endline "READY"; if read_line () <> "CONTINUE" then failwith "expected control"
let cursor env runtime binding grant target =
  let module K = Portable_keyset in
  let module C = Framework_crypto in
  let directory = Sys.getenv "FW_CURSOR_KEYS" in
  let provision id =
    let material = Bytes.of_string (In_channel.with_open_bin (Filename.concat directory id) In_channel.input_all) in
    Fun.protect ~finally:(fun () -> Bytes.fill material 0 (Bytes.length material) '\000') (fun () ->
      ok (Framework_crypto_bootstrap.Provisioning.encryption_key_of_master runtime K.purpose
        ~id:(ok (C.Key_id.make id)) material)) in
  let current, previous = match Sys.getenv_opt "FW_CURSOR_MODE" with
    | Some "rotate" -> provision "new", [provision "old"]
    | Some "retire" -> provision "new", []
    | _ -> provision "old", [] in
  Fun.protect ~finally:(fun () -> List.iter C.Encryption.destroy_key (current :: previous)) (fun () ->
    let keys = ok (C.Encryption.keyring ~current ~previous) in
    let service = ok (K.create ~runtime ~keys ~clock:(Eio.Stdenv.clock env) ~dataset:"shared-notes" ~ttl_seconds:300) in
    let route = ok (Framework_core.Safe_url.of_string "/tenant") in
    let policy = Option.value ~default:"notes.read" (Sys.getenv_opt "FW_CURSOR_POLICY") in
    let reader = ok (K.shared service ~binding ~route ~policy ~version:1 Shared_table.pages) in
    let after = Option.map (fun token -> ok (Framework_core.Cursor_token.of_string token))
      (Sys.getenv_opt "FW_CURSOR_AFTER") in
    if action="cursor-park" then parked ();
    let token edge = Option.value ~default:"none" (Option.map Framework_core.Cursor_token.to_string edge) in
    let items rows = String.concat "," (List.map Int64.to_string rows) in
    let result =
      if Sys.getenv_opt "FW_CURSOR_WINDOW" = Some "1" then
        Result.map (fun (page : _ K.window) ->
          String.concat " " [items page.items; token page.previous; token page.next])
          (K.shared_navigate reader ~grant ~tenant:target () ?cursor:after ())
      else Result.map (fun (page : _ K.page) ->
        let next = Option.value ~default:"last" (Option.map Framework_core.Cursor_token.to_string page.next) in
        items page.items ^ " " ^ next)
        (K.shared_page reader ~grant ~tenant:target () ?after ()) in
    match result with
    | Error K.Invalid_cursor -> "invalid cursor"
    | Error (K.Database error) -> Error.message error
    | Error _ -> "cursor service failed"
    | Ok result -> result)

let run env a data issuer tokens passwords dummy =
  let admission = ok (Admission.of_pool a) in
  let server = ok (A.create ~pool:a ~admission ~token_runtime:tokens ~password_runtime:passwords ~dummy) in
  let binding = B.bind ~data ~issuer Shared_table.layout in
  let report value = print_endline (match value with Ok s -> s | Error e -> Error.message e) in
  if action="bind" then report (Result.map (fun _ -> "bound") binding) else
  let binding = ok binding in
  let graph = ok (B.bind_relations ~data ~issuer Related_tables.models) in
  let session = Sys.getenv "FW_FIXTURE_SESSION" and csrf = Sys.getenv "FW_FIXTURE_CSRF" in
  let bulk = String.starts_with ~prefix:"bulk-" action in
  let versioned = String.starts_with ~prefix:"versioned-" action in
  let held_note = ref None and held_soft = ref None in
  let soft = String.starts_with ~prefix:"soft-" action in
  let jsonb = String.starts_with ~prefix:"jsonb-" action in
  let held_json = ref None in
  let change = jsonb || soft || versioned || bulk ||
    List.mem action ["change";"abort";"hold";"bad-csrf";"batch-insert";"swapped-batch";
      "upsert-first";"upsert-mixed";"upsert-forged";"batch-update";"batch-delete";
      "partition-update";"partition-delete"] in
  let retained = ref [] in
  let invoke ?(session=session) ?(csrf=csrf) ?(change=change) target =
    let headers=["cookie","fw-dev-session=" ^ session ^ "; fw-dev-csrf=" ^ csrf;
                 "origin","http://127.0.0.1:54321";"content-type","application/x-www-form-urlencoded"] in
    let outcome = ref "no-grant" and escape = ref (fun () -> ()) in
    let wire = F.with_request (Eio.Stdenv.mono_clock env) server tokens ~meth:(if change then "POST" else "GET")
      ~path:"/tenant" ~headers ~body:(if change then "_token=" ^ (if action="bad-csrf" then String.make 43 'A' else csrf) else "")
      (fun service scope attempt input ->
        let reply () = Ok (Reply.unchanged_cookies attempt (fun () -> Ok (F.B.clean_redirect F.clean_target))) in
        let capture result = outcome := (match result with Ok s -> s | Error e -> Error.message e); reply () in
        if change then (
          let* request,_ = A.Input.recipient_change ~expected:[] scope attempt input in
          R.with_change ~pool:data service scope attempt request (fun grant ->
            if action="batch-insert" then capture (B.change grant binding ~tenant:target (fun access ->
              Result.map string_of_int (T.insert_batch access Shared_table.add_values [601L;602L])))
            else if action="swapped-batch" then capture (B.change grant binding ~tenant:target (fun access ->
              Result.map string_of_int (T.insert_batch access Shared_table.swapped_batch [target])))
            else if jsonb then (
              let module V = Versioned_model in
              capture (let* writer=B.bind_versioned ~data ~issuer Shared_table.json_tracked in
                let row=Option.get !held_json in
                let value, payload = match action with
                  | "jsonb-pair" -> 12L, {|{"pair":true}|}
                  | "jsonb-tamper" -> fst (V.value row), {|{"tamper":true}|}
                  | "jsonb-tamper-other" -> fst (V.value row), {|{"tamper-other":true}|}
                  | _ -> fst (V.value row), {|{ "score": 1.500 }|} in
                let* proposed = Jsonb.of_string payload in
                let* event = B.versioned_change grant writer ~tenant:target (V.Replace (row,(value,Some proposed))) in
                match event with V.Replaced (_,updated) ->
                  let actual, payload = V.value updated in
                  let rendered = Option.fold ~none:"SQL NULL" ~some:Jsonb.to_string payload in
                  Ok (if action="jsonb-pair" then Printf.sprintf "%Ld/%s" actual rendered else rendered)
                | _ -> Error Error.Invalid_data))
            else if List.mem action ["upsert-first";"upsert-mixed";"upsert-forged"] then capture (
              let* binding = B.bind ~data ~issuer Shared_table.upsert_layout in
              let batch,rows = match action with
                | "upsert-first" -> Shared_table.upsert, ["shared",Int64.add 100L target]
                | "upsert-forged" -> Shared_table.forged_tenant_upsert, ["forged",target]
                | _ -> Shared_table.upsert, ["shared",Int64.add 200L target; "fresh",Int64.add 300L target] in
              B.change grant binding ~tenant:target (fun access ->
                Result.map string_of_int (T.upsert_batch access batch rows)))
            else if action="batch-update" || action="batch-delete" then capture (
              let module G = Related_tables in
              let* binding = B.bind ~data ~issuer G.document_layout in
              let keys = List.map Int64.of_string (String.split_on_char ',' Sys.argv.(3)) in
              B.change grant binding ~tenant:target (fun access ->
                Result.map string_of_int (if action="batch-update" then
                  T.update_batch access G.batch_update keys 900L else T.delete_batch access G.batch_delete keys)))
            else if action="partition-update" || action="partition-delete" then capture (
              let* binding = B.bind ~data ~issuer Shared_table.partition_layout in
              let keys = List.map Int64.of_string (String.split_on_char ',' Sys.argv.(3)) in
              B.change grant binding ~tenant:target (fun access ->
                Result.map string_of_int (if action="partition-update" then
                  T.update_batch access Shared_table.partition_update keys 999L
                else T.delete_batch access Shared_table.partition_delete keys)))
            else if soft then (
              let module V = Versioned_model in
              let result =
                let* writer=B.bind_versioned ~data ~issuer Shared_table.soft_tracked in
                let row=Option.get !held_soft in
                if action="soft-delete" then (
                  let* event=B.versioned_change grant writer ~tenant:target (V.Delete row) in
                  match event with V.Deleted r when Option.is_some (V.deleted_at r) -> Ok "soft-deleted"
                  | _ -> Error Error.Invalid_data)
                else if action="soft-force" then
                  Result.map (fun () -> "purged") (B.versioned_force_delete grant writer ~tenant:target row)
                else let* result=B.versioned_restore grant writer ~tenant:target row in
                  if V.deleted_at result=None then Ok "restored" else Error Error.Invalid_data in
              capture result)
            else if versioned then (
              let module V=Versioned_model in
              let revision r=V.revision_number (V.revision r) in
              let result = if action="versioned-create-delete" then (
                let* writer=B.bind_versioned ~data ~issuer Shared_table.tracked in
                let* made=B.versioned_change grant writer ~tenant:target (V.Create 4321L) in
                match made with
                | V.Created row -> let* event=B.versioned_change grant writer ~tenant:target (V.Delete row) in
                    (match event with V.Deleted r when revision r=1L -> Ok "created/deleted" | _->Error Error.Invalid_data)
                | _ -> Error Error.Invalid_data)
              else (
                let after access _ =
                  if action="versioned-bad-hook" then Result.map (fun _->()) (T.exec access Shared_table.put 555L)
                  else Ok () in
                let* writer=B.bind_versioned ~data ~issuer ~hooks:{V.no_hooks with after} Related_tables.tracked in
                let old=Option.get !held_note in
                let* changed=B.versioned_change grant writer ~tenant:target (V.Replace (old,1234L)) in
                match changed with V.Replaced (_,row) when revision row=Int64.succ (revision old) ->
                  Ok "changed" | _ -> Error Error.Invalid_data) in
              capture result)
            else if bulk then (
              let module G = Related_tables in
              let operation = if action<>"bulk-pivot" then G.direct_change else G.pivot_change in
              let source = Relation.key G.folders 7L in
              let targets = if !retained<>[] then !retained else
                List.map (Relation.key G.documents) (String.split_on_char ',' Sys.argv.(3) |> List.map Int64.of_string) in
              let result = let* writer = B.bind_change ~data ~issuer operation in
                let* outcome = B.update grant writer ~tenant:target ~source ~targets
                  ~expected:(Int64.of_string Sys.argv.(4)) ~replacement:(Int64.of_string Sys.argv.(5)) in
                Ok (match outcome with Relation.Change.Changed n -> "changed " ^ string_of_int n
                  | Relation.Change.Already_at_value n -> "already " ^ string_of_int n) in
              capture result)
            else capture (B.change grant binding ~tenant:target (fun access ->
              let* count = T.exec access Shared_table.put 88L in
              if action="hold" then parked ();
              if action="abort" then Error Error.Conflict else Ok (string_of_int count)))))
        else (
          let* request = A.Input.recipient_read scope attempt input in
          R.with_reader ~pool:data service scope attempt request (fun grant ->
            if action="park-grant" then parked ();
            if action="hold-definition" then
              capture (B.read grant binding ~tenant:target (fun access ->
                parked ();
                Result.map (fun rows -> String.concat "," (List.map Int64.to_string rows))
                  (T.collect access Shared_table.all ())))
            else if action="hold-graph-definition" || action="admit-graph" then
              capture (B.relations ~max_queries:1 grant graph ~tenant:target (fun access ->
                if action="hold-graph-definition" then parked ();
                Result.map string_of_int (Postgres.Relations.queries_used access)))
            else if jsonb then (
              capture (let* reader=B.bind_versioned ~data ~issuer Shared_table.json_tracked in
                let key=Relation.key Shared_table.soft_model 10L in
                let* row=B.versioned_find grant reader ~tenant:target key in
                match row with None -> Error Error.Not_found
                | Some row ->
                    held_json:=Some row;
                    Ok (Option.fold ~none:"SQL NULL" ~some:Jsonb.to_string (snd (Versioned_model.value row)))))
            else if String.starts_with ~prefix:"scoped-read-" action then
              capture (let* reader = B.bind_versioned ~data ~issuer Shared_table.scoped_soft_tracked in
                let key = Relation.key Shared_table.soft_model 10L in
                if action="scoped-read-deleted" then
                  let* row = B.versioned_find_with_visibility ~visibility:Versioned_model.Only_deleted
                    grant reader ~tenant:target key in
                  Ok (match row with None -> "none" | Some row -> Int64.to_string (Versioned_model.value row))
                else
                  let scope = if action="scoped-read-refine" then Some (Shared_table.soft_scope 22L) else None in
                  let* row = B.versioned_find_projected ?scope grant reader ~tenant:target Shared_table.soft_projection key in
                  Ok (match row with None -> "none" | Some (id,value) -> Printf.sprintf "%Ld/%Ld" id value))
            else if soft then (
              let module V = Versioned_model in
              capture (let* reader=B.bind_versioned ~data ~issuer Shared_table.soft_tracked in
                let key=Relation.key Shared_table.soft_model 10L in
                let* row=if action="soft-default" || action="soft-delete"
                  then B.versioned_find grant reader ~tenant:target key
                  else B.versioned_find_with_visibility ~visibility:V.Only_deleted grant reader ~tenant:target key in
                match row with
                | None -> Ok "none"
                | Some row -> held_soft:=Some row; Ok (Printf.sprintf "held %Ld" (V.value row))))
            else if action="cursor" || action="cursor-park" then (
              outcome := cursor env tokens binding grant target; reply ())
            else if versioned then (
              capture (let* reader=B.bind_versioned ~data ~issuer Related_tables.tracked in
                let* row=B.versioned_find grant reader ~tenant:target (Relation.key Related_tables.documents 10L) in
                match row with Some row -> held_note:=Some row; Ok "held" | None -> Error Error.Not_found))
            else if action="actor-key" || bulk then (
              let module G=Related_tables in let module Load=Postgres.Relations in
              capture (B.relations ~max_queries:1 grant graph ~tenant:target (fun a->
                match !retained with
                | [] -> let* found=Load.load a G.children (Relation.key G.folders 7L) in
                        retained := List.map (fun x->x.Relation.key) found.items; Ok "held"
                | keys -> Result.map (fun _->"unexpected key") (Load.eager a G.owner keys))))
            else if action="search" then capture (
              let* binding = B.bind ~data ~issuer Shared_table.upsert_layout in
              B.read grant binding ~tenant:target (fun access ->
                Result.map (fun rows -> String.concat "," (List.map Int64.to_string rows))
                  (T.collect access Shared_table.search_keys Sys.argv.(3))))
            else if action="related-same" || action="related-cross" then
              capture (B.read grant binding ~tenant:target (fun access ->
                let inner = if action="related-same" then Shared_table.id else Shared_table.other_id in
                Result.map (fun rows -> String.concat "," (List.map Int64.to_string rows))
                  (T.collect access (Shared_table.related inner) ())))
            else if List.mem action ["vector-nearest";"vector-cross";"vector-exact-match"] then
              capture (let* binding =
                if action="vector-cross" then Ok binding
                else B.bind ~data ~issuer Shared_table.vector_layout in
                B.read grant binding ~tenant:target (fun access ->
                  let column = Shared_table.vector_column in
                  let search = Vector.nearest column ~metric:L2 ~mode:Exact ~limit:4 in
                  let* vector = Vector.input column [|1.;0.;0.|] in
                  let* vector = if action="vector-exact-match" then Vector.within_distance L2 ~max_distance:0. vector else Ok vector in
                  let* hits = Framework_db_vector.shared_tenant access (Shared_table.vector_approval ()) search vector in
                  Ok (String.concat "," (List.map (fun (hit:Vector.hit) ->
                    Printf.sprintf "%Ld/%g" hit.key hit.distance) hits))))
            else if action="join-same" || action="join-cross" then
              capture (B.read grant binding ~tenant:target (fun access ->
                Result.map (fun rows -> String.concat "," (List.map (fun (left,right) ->
                  Int64.to_string left ^ ":" ^ Option.fold ~none:"-" ~some:Int64.to_string right) rows))
                  (T.collect access (Shared_table.join ~cross:(action="join-cross")) ())))
            else if action="union-same" || action="union-cross" then
              capture (B.read grant binding ~tenant:target (fun access ->
                let query = if action="union-same" then Shared_table.union_same else Shared_table.union_cross in
                Result.map (fun rows -> String.concat "," (List.map Int64.to_string rows))
                  (T.collect access query ())))
            else if action="aggregate" then
              capture (B.read grant binding ~tenant:target (fun access ->
                let* count = T.find access Shared_table.count 10L in
                let* exists = T.find access Shared_table.exists 10L in
                Ok (Printf.sprintf "%Ld %b" count exists)))
            else if action="maximum" then
              capture (B.read grant binding ~tenant:target (fun access ->
                Result.map (Option.fold ~none:"empty" ~some:Int64.to_string)
                  (T.find access Shared_table.maximum 20L)))
            else if action="decimal-aggregates" || action="wrong-decimal-aggregate" then
              capture (B.read grant binding ~tenant:target (fun access ->
                let show = Option.fold ~none:"empty" ~some:Query.Decimal.to_string in
                if action="wrong-decimal-aggregate" then Result.map show (T.find access Shared_table.other_sum ())
                else
                  let* sum = T.find access Shared_table.sum 10L in
                  let* avg = T.find access Shared_table.average 10L in
                  Ok (show sum ^ " " ^ show avg)))
            else if action="value-groups" then
              capture (B.read grant binding ~tenant:target (fun access ->
                let* groups = T.collect access Shared_table.value_groups () in
                let* singles = T.collect access Shared_table.qualifying_groups 1L in
                let* repeated = T.collect access Shared_table.qualifying_groups 2L in
                assert (singles = groups && repeated = []);
                Ok (String.concat "," (List.map (fun (v,n) -> Printf.sprintf "%Ld/%Ld" v n) groups))))
            else if action="either-count" then
              capture (B.read grant binding ~tenant:target (fun access ->
                let* rows = T.find access Shared_table.either_count 10L in
                let* values = T.find access Shared_table.distinct_values 10L in
                Ok (Printf.sprintf "%Ld %Ld" rows values)))
            else if action="wrong-aggregate" then
              capture (B.read grant binding ~tenant:target (fun access ->
                Result.map Int64.to_string (T.find access Shared_table.other_count ())))
            else if action="filter-graph" || action="threshold-graph" then
              let module G=Related_tables in let module Load=Postgres.Relations in
              capture (B.relations ~max_queries:2 grant graph ~tenant:target (fun access ->
                let threshold = action="threshold-graph" in
                let first,second,input =
                  if threshold then G.one_child,G.two_children,12L
                  else G.parents_with,G.parents_without,11L in
                let* present=Load.select_parents access first input in
                let* absent=Load.select_parents access second input in
                let* used=Load.queries_used access in assert (used=2);
                let display = List.map (fun row -> Int64.to_string row.Relation.value) in
                Ok (String.concat "," (display present) ^ "/" ^ String.concat "," (display absent))))
            else if action="polymorphic-graph" then (
              let module G=Related_tables in
              capture (B.relations ~max_queries:2 grant graph ~tenant:target (fun a->
                let* rows=Postgres.Relations.polymorphic a G.targets [Relation.key G.assignments 1L] in
                match rows with [_,Some v]->Ok v | _->Error Error.Invalid_data)))
            else if action="pivot-graph" then (
              let module G=Related_tables in let module Load=Postgres.Relations in
              capture (B.relations ~max_queries:2 grant graph ~tenant:target (fun a->
                let root=Relation.key G.folders 7L in
                let* found=Load.load a G.assigned root in
                let* total=Load.load a (Relation.count G.assigned) root in
                let entries=List.map (fun x->let n,p=x.Relation.value in Printf.sprintf "%Ld/%Ld" n p) found.items in
                Ok (Printf.sprintf "%Ld:%s" total (String.concat "," entries)))))
            else if action="graph" || action="cross-graph" then (
              let module G=Related_tables in
              let module Load=Postgres.Relations in
              let loaded=B.relations ~max_queries:2 grant graph ~tenant:target (fun a->
                let* p=Load.load a G.children (Relation.key G.folders 7L) in
                let keys=List.map (fun (x:(_,_) Relation.item)->x.key) p.items in
                let* back=Load.eager a G.owner keys in
                let* used=Load.queries_used a in assert (used=2 && not p.has_more);
                let pairs=List.map2 (fun (child:(_,_) Relation.item) (_,parent)->
                  Printf.sprintf "%Ld/%Ld" child.value (Option.get parent).Relation.value) p.items back in
                Ok (keys,String.concat "," pairs)) in
              let result=Result.bind loaded (fun (keys,summary)->
                if action="cross-graph" then B.relations ~max_queries:1 grant graph ~tenant:(Int64.succ target) (fun a->
                  Result.map (fun _->"unexpected reuse") (Load.eager a G.owner keys))
                else Ok summary) in
              capture result)
            else capture (B.read grant binding ~tenant:target (fun access ->
              let query = if action="wrong-table" then Shared_table.other_rows else Shared_table.all in
              let fetch () = T.collect access query () in
              escape := (fun () -> assert (fetch ()=Error Error.Closed));
              let* rows = fetch () in
              Ok (String.concat "," (List.map Int64.to_string rows))))))) in
    !escape ();
    Printf.printf "%s %s\n%!" (List.nth (String.split_on_char ' ' wire.head) 1) !outcome in
  if jsonb then (
    invoke ~change:false tenant;
    if Option.is_some !held_json && action<>"jsonb-read" then
      match action with
      | "jsonb-actor" -> invoke ~session:(Sys.getenv "FW_OTHER_SESSION") ~csrf:(Sys.getenv "FW_OTHER_CSRF") tenant
      | "jsonb-tenant" -> invoke (Int64.pred tenant)
      | _ -> invoke tenant)
  else if soft then (
    invoke ~change:false tenant;
    match !held_soft,action with
    | None,_ | _,("soft-default" | "soft-only") -> ()
    | Some _,"soft-actor" -> invoke ~session:(Sys.getenv "FW_OTHER_SESSION") ~csrf:(Sys.getenv "FW_OTHER_CSRF") tenant
    | Some _,"soft-tenant" -> invoke (Int64.pred tenant)
    | Some _,_ -> invoke tenant)
  else if versioned && action<>"versioned-create-delete" then (
    invoke ~change:false tenant;
    match action with
    | "versioned-read" -> ()
    | "versioned-actor" -> invoke ~session:(Sys.getenv "FW_OTHER_SESSION") ~csrf:(Sys.getenv "FW_OTHER_CSRF") tenant
    | "versioned-tenant" -> invoke (Int64.pred tenant)
    | "versioned-wait" -> if read_line ()<>"CONTINUE" then failwith "control"; invoke tenant
    | _ -> invoke tenant)
  else if action="bulk-actor" || action="bulk-tenant" || action="bulk-derived" then (
    invoke ~change:false tenant;
    match action with
    | "bulk-actor" -> invoke ~session:(Sys.getenv "FW_OTHER_SESSION") ~csrf:(Sys.getenv "FW_OTHER_CSRF") tenant
    | "bulk-tenant" -> invoke (Int64.pred tenant)
    | _ -> invoke tenant)
  else invoke tenant;
  if action="actor-key" then invoke ~session:(Sys.getenv "FW_OTHER_SESSION") ~csrf:(Sys.getenv "FW_OTHER_CSRF") tenant
  else if action="reuse" then (invoke (Int64.succ tenant); invoke tenant)
  else if action="park-issuer" then (if read_line () <> "CONTINUE" then failwith "control"; invoke tenant)
let () = Eio_main.run @@ fun env ->
  let account = local "framework_account" "FRAMEWORK_TEST_ACCOUNT_URI" in
  let data = local "framework_tenant_shared" "FW_SHARED_DATA" in
  let issuer = local "framework_tenant_issuer" "FW_SHARED_ISSUER" in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let runtime = Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 ~max_waiting:2 in
  ok (runtime (fun tokens -> runtime (fun passwords ->
    let* dummy = Framework_crypto_persistence.Password.record_of_string (Sys.getenv "FW_SHARED_TEST_DUMMY") in
    ok (Postgres.with_pool ~stdenv account (fun a -> Postgres.with_pool ~stdenv data (fun d ->
      Postgres.with_pool ~stdenv issuer (fun i -> run env a d i tokens passwords dummy; Ok ()))));
    Ok ())))
