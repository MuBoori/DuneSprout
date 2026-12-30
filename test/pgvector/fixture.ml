open Framework_db
module V = Framework_db_vector
module P = Postgres
module Q = Query
module L = Schema.Tenant_v1

let result = function Ok value -> value | Error error -> failwith (Error.message error)
let approval = result (V.approve ~version:"0.8.7"
  ~source_sha384:"14abdc52ef6e3847b094485b33013d948762f6bba55913ca626d4aebc2e8ae724b5bbefcea999ead46b9fcd733c02074")
let table = Q.table "fixture_vectors"
let protected = Q.table "tenant_vectors"
let id relation = Q.Key.identity (Q.column relation "id" Sql_type.int64)
let spec relation dimensions = V.column ~key:(id relation) ~name:"embedding" ~dimensions
let public = spec table 3
let private_column = spec protected 3
let vec = result (V.input public [|1.;0.;0.|])
let nearest column metric mode = V.nearest column ~metric ~mode ~limit:10
let even_l2 = nearest public V.L2 V.Exact
let even_cosine = nearest public V.Cosine V.Exact
let hn metric = nearest public metric V.Hnsw
let tenant = Q.column protected "tenant_id" Sql_type.int64
let text = Sql_type.text ~max_bytes:16 ()
let label = Q.column protected "label" text
let layout = L.layout ~id:(Q.Adapter.key_column (id protected)) ~tenant
  ~insert:[L.Field label] ~update:[L.Field label]
let schema = [
  Schema.create_table table [Schema.key_column (id table); V.Schema.column public];
  V.Schema.hnsw ~name:"fixture_vectors_hnsw_l2" ~metric:V.L2 public;
  V.Schema.hnsw ~name:"fixture_vectors_hnsw_cosine" ~metric:V.Cosine public] @
  L.authority @ [Schema.create_table protected [Schema.key_column (id protected);L.tenant_reference tenant;
    Schema.column "label" text;V.Schema.column private_column]] @ L.protect layout @ L.grants ~login:"vector_reader" layout
let print directives = List.iter (fun action -> print_endline (Schema.sql action ^ ";")) directives

let keys hits = List.map (fun (hit:V.hit) -> hit.key) hits
let close actual expected = Float.abs (actual -. expected) < 0.000001
let expect_distances hits expected =
  let actual = List.map (fun (hit:V.hit) -> hit.distance) hits in
  assert (List.length actual = List.length expected && List.for_all2 close actual expected)

let pool env config callback =
  result (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) (result config) callback)

let runtime env action =
  pool env (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) (fun pool ->
    let bind plan = V.Public.bind ~pool approval plan in
    let l2 () = result (V.Public.nearest (result (bind even_l2)) vec) in
    (match action with
     | "unkeyed" ->
         let one = V.nearest public ~metric:V.L2 ~mode:V.Exact ~limit:1 in
         assert (bind one = Error Error.Invalid_config)
     | "tenant-keyed-only" ->
         assert (bind (nearest private_column V.L2 V.Exact) = Error Error.Invalid_config)
     | "unavailable" -> assert (bind even_l2 = Error Error.Invalid_config)
     | "catalog-recheck" ->
         let live = result (bind even_l2) in
         print_endline "ready";
         assert (read_line () = "revoked");
         assert (V.Public.nearest live vec = Error Error.Invalid_config);
         print_endline "denied";
         assert (read_line () = "regranted");
         assert (keys (result (V.Public.nearest live vec)) = [4L;5L;1L;3L;2L]);
         print_endline "recovered";
         assert (read_line () = "moved");
         assert (V.Public.nearest live vec = Error Error.Invalid_config)
     | "public" ->
         assert (bind (nearest (spec table 2) V.L2 V.Exact) = Error Error.Invalid_config);
         let hits = l2 () in
         assert (keys hits = [4L;5L;1L;3L;2L]);
         expect_distances hits [1.;1.;2.;3.;sqrt 17.];
         let cosine = result (bind even_cosine) in
         let hits = result (V.Public.nearest cosine vec) in
         assert (keys hits = [1L;5L;2L;3L]);
         expect_distances hits [0.;0.;1.;2.];
         let nearby metric cutoff = result (V.within_distance metric ~max_distance:cutoff vec) in
         let l2 = result (bind even_l2) in
         assert (keys (result (V.Public.nearest l2 (nearby V.L2 1.))) = [4L;5L]);
         assert (V.Public.nearest l2 (nearby V.L2 0.99) = Ok []);
         assert (keys (result (V.Public.nearest cosine (nearby V.Cosine 0.))) = [1L;5L]);
         assert (V.Public.nearest cosine (nearby V.L2 1.) = Error Error.Invalid_data);
         let zero = result (V.input public [|0.;0.;0.|]) in
         assert (V.Public.nearest cosine zero = Error Error.Invalid_data);
         assert (V.Public.nearest cosine (result (V.input (spec table 2) [|1.;0.|])) = Error Error.Invalid_data);
         let approximate_binding = result (bind (hn V.L2)) in
         assert (List.sort Int64.compare (keys (result (V.Public.nearest approximate_binding (nearby V.L2 1.))))
           = [4L;5L]);
         let approximate = result (V.Public.nearest (result (bind (hn V.L2))) vec) in
         assert (List.sort Int64.compare (keys approximate)=[1L;2L;3L;4L;5L]);
         print_endline "Exact L2 and cosine scores, exact key ties, bounded input and explicit HNSW passed."
     | _ -> failwith "vector test action");
    Ok ())

let scoped env =
  let user="vector_reader" in
  pool env (P.Config.local_runtime ~user ~uri:(Sys.getenv "VECTOR_TENANT_URI") ()) (fun pool ->
    let binding = result (P.Tenant.bind ~pool ~login:user ~tenant_id:1L layout) in
    let hits = result (P.Tenant.run binding (fun a ->
      V.tenant a approval (nearest private_column V.L2 V.Exact) vec)) in
    assert (keys hits = [1L]);
    expect_distances hits [1.];
    let restricted = result (V.within_distance V.L2 ~max_distance:0. vec) in
    assert (P.Tenant.run binding (fun a -> V.tenant a approval (nearest private_column V.L2 V.Exact) restricted) = Ok []);
    assert (P.Tenant.run binding (fun a -> V.tenant a approval even_l2 vec) = Error Error.Invalid_config);
    let wrong_tenant = result (P.Tenant.bind ~pool ~login:user ~tenant_id:2L layout) in
    assert (P.Tenant.run wrong_tenant (fun a -> V.tenant a approval (nearest private_column V.L2 V.Exact) vec) =
      Error Error.Unsafe_role);
    print_endline "Qualified tenant filter, wrong source rejection and wrong tenant rejection.";
    Ok ())

let () = match Sys.argv.(1) with
  | "provision" -> print (V.Schema.provision approval @ List.map (fun login -> V.Schema.grant_usage ~login)
      ["framework_app";"framework_migrator";"vector_reader"])
  | "ddl" -> print schema
  | "sql" ->
      let plan = match Sys.argv.(2) with "exact" -> even_l2 | "l2" -> hn V.L2 | "cosine" -> hn V.Cosine
        | _ -> failwith "invalid plan" in
      let input = if Array.length Sys.argv = 4 then
          result (V.within_distance (if Sys.argv.(2)="cosine" then Cosine else L2) ~max_distance:1. vec)
        else vec in
      let request,_ = Vector.Adapter.request plan ~tenant:None input in
      Format.printf "%a@." Caqti.Template.Request.pp request
  | "tenant-keyed-only" | "tenant" when Option.is_some (Sys.getenv_opt "VECTOR_TENANT_URI") ->
      Eio_main.run scoped
  | action -> Eio_main.run (fun env -> runtime env action)
