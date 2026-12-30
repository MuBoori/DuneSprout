open Framework_db
module P = Postgres

let get = function Ok result -> result | Error error -> failwith (Error.message error)

let admin env sql =
  let command = [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-X"; "-qAt"; "-v"; "ON_ERROR_STOP=1";
    "-h"; Sys.getenv "FRAMEWORK_TEST_SOCKET"; "-U"; "framework_admin"; "-d"; "framework_test";
    "-c"; sql] in
  Eio.Process.run (Eio.Stdenv.process_mgr env) command

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  admin env {|
    CREATE TABLE public.index_catalog_fixture (visible integer, covered text, secret text);
    CREATE TABLE public.index_catalog_other (visible integer);
    CREATE TABLE public.index_catalog_not_index (visible integer);
    CREATE INDEX catalog_ix_simple ON public.index_catalog_fixture (visible);
    CREATE INDEX catalog_ix_include ON public.index_catalog_fixture (visible) INCLUDE (covered);
    CREATE INDEX catalog_ix_mixed ON public.index_catalog_fixture (visible,secret);
    CREATE INDEX catalog_ix_expression ON public.index_catalog_fixture (lower(secret));
    CREATE INDEX catalog_ix_partial ON public.index_catalog_fixture (visible) WHERE secret IS NOT NULL;
    CREATE INDEX catalog_ix_other ON public.index_catalog_other (visible);
    CREATE MATERIALIZED VIEW public.index_catalog_materialized AS SELECT 1 AS visible;
    CREATE INDEX catalog_ix_materialized ON public.index_catalog_materialized (visible);
    CREATE TABLE public.index_catalog_partitioned (visible integer, covered text) PARTITION BY RANGE(visible);
    CREATE TABLE public.index_catalog_partition PARTITION OF public.index_catalog_partitioned FOR VALUES FROM(0) TO(100);
    CREATE INDEX catalog_ix_partitioned ON public.index_catalog_partitioned (visible) INCLUDE (covered);
    CREATE INDEX catalog_ix_unattached ON ONLY public.index_catalog_partitioned (covered);
    DO $check$ BEGIN
      IF NOT EXISTS (SELECT FROM pg_catalog.pg_index
        WHERE indexrelid='public.catalog_ix_unattached'::pg_catalog.regclass AND NOT indisvalid) THEN
        RAISE EXCEPTION 'fixture partitioned index must be invalid';
      END IF;
    END $check$;
    CREATE INDEX catalog_ix_leaf ON public.index_catalog_partition (visible);
    CREATE ROLE index_catalog_reader NOLOGIN;
    GRANT SELECT (covered) ON public.index_catalog_fixture TO index_catalog_reader;
    CREATE SCHEMA index_catalog_hidden;
    CREATE TABLE index_catalog_hidden.shadow (visible integer);
    CREATE INDEX catalog_ix_shadow ON index_catalog_hidden.shadow (visible);
    GRANT USAGE ON SCHEMA index_catalog_hidden TO framework_app;
    GRANT SELECT ON index_catalog_hidden.shadow TO framework_app;
    GRANT SELECT (visible) ON public.index_catalog_fixture TO framework_app;
    GRANT SELECT ON public.index_catalog_other, public.index_catalog_materialized TO framework_app;
    GRANT SELECT (visible,covered) ON public.index_catalog_partitioned TO framework_app;
  |};
  let table = "index_catalog_fixture" in
  let long_table = String.make 62 't' and long_index = String.make 62 'i' in
  admin env (Printf.sprintf {|
    CREATE TABLE public.%sa (visible int);
    CREATE INDEX %sa ON public.%sa (visible);
    GRANT SELECT ON public.%sa TO framework_app;
  |}
    long_table long_index long_table long_table);
  let config = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  get (P.with_connection ~stdenv config (fun session ->
    let check expected table index =
      let actual = get (P.Catalog.has_index session (Identifier.make table) (Identifier.make index)) in
      if actual <> expected then failwith (Printf.sprintf "unexpected visibility for %s.%s" table index) in
    check true table "catalog_ix_simple";
    List.iter (check false table)
      ["catalog_ix_include";"catalog_ix_mixed";"catalog_ix_partial";"catalog_ix_expression";
       "catalog_ix_missing";"catalog_ix_other";"index_catalog_not_index"];
    check true "index_catalog_other" "catalog_ix_other";
    check false "index_catalog_missing" "catalog_ix_simple";
    check false "index_catalog_materialized" "catalog_ix_materialized";
    check false "shadow" "catalog_ix_shadow";
    check true (long_table ^ "a") (long_index ^ "a");
    check false (long_table ^ "b") (long_index ^ "a");
    check false (long_table ^ "a") (long_index ^ "b");

    check true "index_catalog_partitioned" "catalog_ix_partitioned";
    check false "index_catalog_partitioned" "catalog_ix_unattached";
    check false "index_catalog_partitioned" "catalog_ix_leaf";
    check false "index_catalog_partition" "catalog_ix_leaf";
    admin env "GRANT SELECT (visible) ON public.index_catalog_partition TO framework_app";
    check true "index_catalog_partition" "catalog_ix_leaf";

    admin env "GRANT index_catalog_reader TO framework_app";
    check true table "catalog_ix_include";
    admin env "REVOKE index_catalog_reader FROM framework_app";
    check false table "catalog_ix_include";
    admin env "GRANT SELECT (covered, secret) ON public.index_catalog_fixture TO framework_app";
    check true table "catalog_ix_include";
    check true table "catalog_ix_mixed";
    check false table "catalog_ix_expression";
    check false table "catalog_ix_partial";
    admin env "GRANT SELECT ON public.index_catalog_fixture TO framework_app";
    check true table "catalog_ix_expression";
    check true table "catalog_ix_partial";
    admin env {|
      REVOKE SELECT ON public.index_catalog_fixture FROM framework_app;
      GRANT SELECT (visible,covered) ON public.index_catalog_fixture TO framework_app;
    |};
    check false table "catalog_ix_expression";
    check false table "catalog_ix_partial";
    check true table "catalog_ix_include";
    admin env "REVOKE SELECT (covered) ON public.index_catalog_fixture FROM framework_app";
    check false table "catalog_ix_include";
    check true table "catalog_ix_simple";

    admin env "REVOKE USAGE ON SCHEMA public FROM framework_app";
    Fun.protect ~finally:(fun () -> admin env "GRANT USAGE ON SCHEMA public TO framework_app")
      (fun () -> check false table "catalog_ix_simple");
    check true table "catalog_ix_simple";
    Ok ()));
  let closed = get (P.with_connection ~stdenv config (fun session -> Ok session)) in
  assert (P.Catalog.has_index closed (Identifier.make table) (Identifier.make "catalog_ix_simple") =
    Error Error.Closed);
  print_endline "Verified bound runtime index presence, exact relation membership and current grants."
