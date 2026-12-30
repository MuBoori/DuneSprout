open Framework_db
open Router_checks
module O = Framework_db_pq_operator

let approved = function Ok value -> value | Error _ -> failwith "operator decision"
let serial =
  let view = Query.table "fw_route_tls_identity" in
  let col = Query.column view "serial" (Sql_type.text ~max_bytes:64 ()) in
  Query.Read.find view ~params:Sql_type.unit (Query.field col) ~where:Query.all

let scope ?(revoked_through=0L) env helper directory role f =
  match O.with_operator env ~helper ~socket_parent:directory ~role ~database:"postgres"
    ~revoked_through f with
  | Ok ((), O.Clean) -> ()
  | _ -> failwith "operator cleanup"

let main env helper root mode generations =
  let candidate offset sequence =
    approved (O.generation ~sequence ~bundle:generations.(offset) ~sha384:generations.(offset+1)) in
  let directory suffix = Filename.concat root (suffix^"-operator") in
  scope env helper (directory "primary") "fw_primary_reader" @@ fun po pc ->
  scope env helper (directory "standby") "fw_standby_reader" @@ fun so sc ->
  if mode = "collapsed" then begin
    check "collapsed connectors" (Error O.Invalid) (O.read_router ~primary:pc ~standby:pc);
    print_endline "collapsed_refused"
  end else begin
    let router = approved (O.read_router ~primary:pc ~standby:sc) in
    let p_result = O.activate po (candidate 0 1L) in
    let s_result = O.activate so (candidate 2 1L) in
    let refused failure admitted read_other =
      check "refused endpoint warmup" (Error O.Unavailable) failure;
      approved admitted;
      check "available peer" (Ok (Some 1)) (read_other read 1) in
    (match mode, p_result, s_result with
     | "both_failed", _, _ ->
         check "primary activation" (Error O.Unavailable) p_result;
         check "standby activation" (Error O.Unavailable) s_result;
         check "primary fallback" (Error Error.Closed) (primary router guard 1);
         check "standby fallback" (Error Error.Closed) (standby router guard 1)
     | "failed_primary", Error _, _ ->
         refused p_result s_result (standby router);
         check "closed primary fallback" (Error Error.Closed) (primary router guard 1)
     | "failed_standby", _, Error _ ->
         refused s_result p_result (primary router);
         check "closed standby fallback" (Error Error.Closed) (standby router guard 1)
     | "rotate", Ok (), Ok () ->
         let p_serial = Option.get (get (R.find_opt router serial ())) in
         let s_serial = Option.get (get (R.find_opt ~consistency:R.May_lag router serial ())) in
         check "bad candidate" (Error O.Unavailable) (O.activate po (candidate 4 2L));
         check "candidate preserved primary" p_serial (Option.get (get (R.find_opt router serial ())));
         approved (O.activate po (candidate 6 2L));
         if p_serial = Option.get (get (R.find_opt router serial ())) then failwith "primary certificate unchanged";
         check "primary rotation preserved standby" s_serial (Option.get (get (R.find_opt ~consistency:R.May_lag router serial ())));
         approved (O.activate so (candidate 8 2L));
         if s_serial = Option.get (get (R.find_opt ~consistency:R.May_lag router serial ())) then failwith "standby certificate unchanged";
         approved (O.revoke so ~through:2L);
         check "standby revocation fallback" (Error Error.Closed) (standby router guard 1);
         check "standby revocation floor" (Error O.Superseded) (O.activate so (candidate 8 2L));
         check "standby revocation preserved primary" (Ok (Some 1)) (primary router read 1)
     | _, _, _ ->
         approved p_result;
         approved s_result;
         if String.starts_with ~prefix:"tenant_" mode then Router_tenant_checks.run mode router
         else run env mode router);
    print_endline "routed"
  end

let restart env helper root mode arguments =
  let floor = Int64.of_string arguments.(0) in
  let candidate offset sequence =
    approved (O.generation ~sequence ~bundle:arguments.(offset) ~sha384:arguments.(offset+1)) in
  let issued_serial connector =
    Option.get (get (O.use connector (fun session ->
      Postgres.find_opt session (Query.Adapter.read_statement serial) ()))) in
  scope ~revoked_through:floor env helper (Filename.concat root "primary-operator") "fw_primary_reader"
    (fun op connector ->
      let old = candidate 1 1L in
      match mode with
      | "restart_revoke" ->
          approved (O.activate op old);
          print_endline (issued_serial connector);
          if read_line () <> "revoke" then failwith "expected persisted revocation";
          approved (O.revoke op ~through:1L);
          check "retired connector" (Error Error.Closed) (O.use connector (fun _ -> Ok ()));
          print_endline "revoked"
      | "restart_refuse" | "restart_recover" ->
          check "persisted revocation" (Error O.Superseded) (O.activate op old);
          check "cold connector" (Error Error.Closed) (O.use connector (fun _ -> Ok ()));
          if mode = "restart_refuse" then print_endline "superseded"
          else (
            approved (O.activate op (candidate 3 2L));
            print_endline (issued_serial connector))
      | _ -> invalid_arg "unknown restart operation")

let () =
  if Array.length Sys.argv = 2 && Sys.argv.(1) = "tenant_schema" then
    Router_tenant_checks.print_schema ()
  else Eio_main.run @@ fun env ->
  let helper, root, mode = Sys.argv.(1), Sys.argv.(2), Sys.argv.(3) in
  let arguments = Array.sub Sys.argv 4 (Array.length Sys.argv - 4) in
  if String.starts_with ~prefix:"restart_" mode then restart env helper root mode arguments
  else main env helper root mode arguments
