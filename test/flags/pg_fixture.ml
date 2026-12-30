module F = Framework_flags
module B = Flag_bootstrap
module Pg = Flag_postgres
module P = Framework_db.Postgres
module M = Framework_migrate.Migration
let get = Result.get_ok
let id n = get (F.id (Printf.sprintf "%032x" n))
let beta default = get (B.boolean ~slot:1 ~name:"beta" ~version:1 ~default ())
let flag = beta false
let option_flag = get (B.variants ~slot:2 ~name:"options" ~version:1 ~equal:String.equal
  ~values:["base","base";"trial","trial"] ~default:"base" ~rollout:(5000,"trial") ())
let catalog flag = get (B.catalog [B.Flag flag;B.Flag option_flag])
let tenant n = F.user ~tenant:(id n) ~user:(id 20)
let show fn = function
  | Ok x -> print_endline (fn x)
  | Error e -> print_endline (match e with
    | F.Invalid -> "invalid" | Unregistered -> "unregistered" | Pin_mismatch -> "pin_mismatch"
    | Corrupt -> "corrupt" | Full -> "full" | Audit_full -> "audit_full" | Conflict -> "conflict"
    | Unavailable -> "unavailable" | Commit_unknown -> "commit_unknown")
let receipt (r:B.receipt) = Printf.sprintf "%Ld/%s/%s" r.revision r.action r.target
let on_pool env fn =
  let cfg = get (P.Config.runtime ~uri:(Sys.getenv "FLAG_TEST_URI") ()) in
  get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool -> fn pool; Ok ()))
let print_receipt = show (Option.fold ~none:"missing" ~some:receipt)
let main env = function
  | ["migrate"] | ["migrate-duplicate"] as args ->
      let cfg = get (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let migration = M.create ~version:"20261206070001" ~name:"feature_flags"
          ~up:(Pg.schema (catalog flag)) ~down:None in
      let migrations = if args=["migrate"] then [migration] else
        let moved = get (B.boolean ~slot:3 ~name:"beta" ~version:1 ~default:true ()) in
        [migration; M.create ~version:"20261206070002" ~name:"conflicting_flag_pin"
           ~up:[Pg.provision moved] ~down:None] in
      (match Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv) cfg (M.manifest migrations) with
       | Ok applied -> print_endline (string_of_int (List.length applied))
       | Error _ -> print_endline "refused")
  | args -> on_pool env (fun pool ->
      let cfg = catalog flag in
      let reader = Pg.reader ~pool cfg and operator = Pg.operator ~pool cfg in
      match args with
      | ["resolve";tenant_id] -> show string_of_bool (Feature_page.compact_layout ~reader ~flag ~tenant:(id (int_of_string tenant_id)) ~user:(id 20))
      | ["fallback"] -> show string_of_bool (Feature_page.layout_with_default ~reader ~flag ~tenant:(id 1) ~user:(id 20))
      | ["rollout";tenant_id] -> show Fun.id (F.resolve reader option_flag (tenant (int_of_string tenant_id)))
      | ["changed"] ->
          let mismatch = beta true in
          show string_of_bool (F.resolve (Pg.reader ~pool (catalog mismatch)) mismatch (tenant 1))
      | ["audit";op] -> print_receipt (B.audit operator (id (int_of_string op)))
      | ["audit-details";op] ->
          let format = function None -> "missing" | Some (r:B.receipt) ->
            assert (r.at_ms>0L);
            String.concat "/" [B.id_text r.actor;B.id_text r.operation;
              Option.value r.previous_assignment ~default:"absent";Option.value r.previous_override ~default:"absent"] in
          show format (B.audit operator (id (int_of_string op)))
      | ["at";rev] -> print_receipt (B.audit_at operator (Int64.of_string rev))
      | ["fill-epoch"] ->
          for rev = 3 to 255 do
            ignore (get (B.change operator ~actor:(id 55) ~operation:(id (1000+rev))
                       ~expected:(Int64.of_int rev) flag (tenant 2) (B.Set false)))
          done;
          show Int64.to_string (B.revision operator)
      | ["change";cmd;op;revision;tenant_id] ->
          let change = match cmd with "set" -> B.Set true | "off" -> B.Set false | "reset" -> B.Reset
            | "purge" -> B.Purge | _ -> failwith "fixture action" in
          show receipt (B.change operator ~actor:(id 101) ~operation:(id (int_of_string op))
                          ~expected:(Int64.of_string revision) flag (tenant (int_of_string tenant_id)) change)
      | ["rotate";op;rev] ->
          show receipt (B.advance_epoch operator ~actor:(id 101) ~operation:(id (int_of_string op))
                          ~expected:(Int64.of_string rev))
      | ["watch"] ->
          let read () = show string_of_bool (F.resolve reader flag (tenant 1)); flush stdout in
          read (); assert (read_line () = "again"); read ()
      | _ -> failwith "unknown fixture invocation")
let () = Eio_main.run (fun env -> main env (List.tl (Array.to_list Sys.argv)))
