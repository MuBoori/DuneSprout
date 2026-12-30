open Framework_db

let psql uri sql =
  let executable = Sys.getenv "FRAMEWORK_TEST_PSQL" in
  let args = [|executable; "-X"; "-w"; "-qAt"; "-v"; "ON_ERROR_STOP=1";
               "-v"; "VERBOSITY=verbose"; "-P"; "null=NULL"; uri; "-c"; sql|] in
  let channels = Unix.open_process_args_full executable args (Unix.environment ()) in
  let output, _, errors = channels in
  let diagnostic = In_channel.input_all errors in
  let result = In_channel.input_all output in
  Unix.close_process_full channels, result, diagnostic

let table = Query.table "legacy_scalars"
let field name scalar = Query.field (Query.column table name scalar)
let select row =
  let query = Query.find table ~params:Sql_type.unit row ~where:Query.all in
  psql (Sys.getenv "FRAMEWORK_TEST_APP_URI") (Query.sql query)

let valid_legacy_values () =
  let open Sql_type in
  let row = Query.pair (field "legacy_int" int)
      (Query.pair (field "legacy_int64" int64)
         (Query.pair (field "legacy_bool" bool)
            (Query.pair (field "null_int" (option int))
               (Query.pair (field "null_int64" (option int64)) (field "null_bool" (option bool)))))) in
  match select row with
  | Unix.WEXITED 0, result, _ ->
      Alcotest.(check string) "fixed scalar values and SQL NULL" "-13|9223372036854775807|t|NULL|NULL|NULL\n" result
  | _ -> Alcotest.fail "valid legacy values could not be read"

let rejects_oversized field =
  match select field with
  | Unix.WEXITED 1, _, diagnostic ->
      Alcotest.(check bool) "invalid scalar diagnostic" true (String.starts_with ~prefix:"ERROR:  22P02:" diagnostic);
      Alcotest.(check bool) "diagnostic stays small" true (String.length diagnostic < 256)
  | _ -> Alcotest.fail "expected an oversized legacy value to fail"

let () =
  let setup = {|
    CREATE TABLE public.legacy_scalars (
      legacy_int TEXT, legacy_int64 TEXT, legacy_bool TEXT,
      null_int TEXT, null_int64 TEXT, null_bool TEXT,
      oversized_int TEXT, oversized_bool TEXT, malformed_int TEXT, malformed_bool TEXT
    );
    GRANT SELECT ON public.legacy_scalars TO framework_app;
    INSERT INTO public.legacy_scalars VALUES (
      '-0013', '+9223372036854775807', 'YES', NULL, NULL, NULL,
      repeat(' ', 4096) || '1', repeat(' ', 4096) || 't',
      repeat('x', 4096), repeat('x', 4096)
    )
  |} in
  (match psql (Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") setup with
   | Unix.WEXITED 0, _, _ -> ()
   | _ -> Alcotest.fail "could not create the legacy values fixture");
  let open Alcotest in
  run "legacy scalar projections" ["real database", [
    test_case "reads valid values and SQL nulls" `Quick valid_legacy_values;
    test_case "rejects oversized valid bigint text" `Quick
      (fun () -> rejects_oversized (field "oversized_int" Sql_type.int));
    test_case "rejects oversized valid boolean text" `Quick
      (fun () -> rejects_oversized (field "oversized_bool" (Sql_type.option Sql_type.bool)));
    test_case "bounds malformed bigint diagnostics" `Quick
      (fun () -> rejects_oversized (field "malformed_int" (Sql_type.option Sql_type.int64)));
    test_case "bounds malformed boolean diagnostics" `Quick
      (fun () -> rejects_oversized (field "malformed_bool" Sql_type.bool));
  ]]
