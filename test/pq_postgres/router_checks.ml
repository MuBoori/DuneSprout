open Framework_db
module P = Postgres
module R = P.Read_router
let get = function Ok x -> x | Error e -> failwith (Error.message e)
let check code expected actual = if actual <> expected then failwith code

let table = Query.table "fw_route_marker"
let id = Query.column table "id" Sql_type.int
let read = Query.Read.find table ~params:(Sql_type.scalar Sql_type.int)
    (Query.field id) ~where:(Query.equal id (Query.param Sql_type.int))
let guard_table = Query.table "fw_route_guard"
let guard_id = Query.column guard_table "id" Sql_type.int
let guard = Query.Read.find guard_table ~params:(Sql_type.scalar Sql_type.int)
    (Query.field guard_id) ~where:(Query.equal guard_id (Query.param Sql_type.int))
let identity =
  let v = Query.table "fw_route_identity" and name = Sql_type.text ~max_bytes:64 () in
  let field label scalar = Query.field (Query.column v label scalar) in
  let row = Query.pair (field "session_login" name) (Query.pair (field "effective_login" name)
      (Query.pair (field "read_only" Sql_type.bool) (field "recovery" Sql_type.bool))) in
  Query.Read.find v ~params:Sql_type.unit row ~where:Query.all

let primary r = R.find_opt r
let standby r = R.find_opt ~consistency:R.May_lag r
let identities r =
  check "primary principal" (Ok (Some ("fw_primary_reader",("fw_primary_reader",(true,false))))) (primary r identity ());
  check "standby principal" (Ok (Some ("fw_standby_reader",("fw_standby_reader",(true,true))))) (standby r identity ())

let fail_closed code = function Error Error.Database -> () | _ -> failwith code

let run env mode router =
  match mode with
  | "paused" ->
      identities router;
      check "primary read-after-commit" (Ok (Some 2)) (primary router read 2);
      check "paused standby" (Ok None) (standby router read 2);
      check "standby earlier row" (Ok (Some 1)) (standby router read 1)
  | "caught_up" ->
      identities router;
      check "replayed row" (Ok (Some 2)) (standby router read 2)
  | "failed_primary" ->
      fail_closed "primary fallback" (primary router guard 1);
      check "standby accessible" (Ok (Some 1)) (standby router read 1)
  | "failed_standby" ->
      fail_closed "standby fallback" (standby router guard 1);
      check "primary accessible" (Ok (Some 1)) (primary router read 1)
  | "both_failed" ->
      fail_closed "wrong primary" (primary router guard 1);
      fail_closed "wrong standby" (standby router guard 1)
  | "warm_transition" ->
      let input = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
      identities router; print_endline "warmed";
      check "loss barrier" "lost" (Eio.Buf_read.line input);
      fail_closed "primary loss fallback" (primary router guard 1);
      check "still in recovery" (Ok (Some 2)) (standby router read 2);
      print_endline "primary_lost";
      check "promotion barrier" "promoted" (Eio.Buf_read.line input);
      check "promoted role refused" (Error Error.Invalid_config) (standby router guard 1);
      fail_closed "failed primary did not select promoted standby" (primary router guard 1)
  | _ -> failwith "unknown router fixture"
