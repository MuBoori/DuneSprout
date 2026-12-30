module Pg = Framework_db.Postgres
module M = Framework_migrate.Migration
module O = Framework_signed_url_once
module P = Framework_signed_url_once_internal
let ok = function Ok v -> v | Error e -> failwith (Framework_db.Error.code e)
let migrated = function Ok v -> v | Error e -> failwith (Framework_migrate.Migrator.code e)
let stdenv env = (env :> Caqti_eio.stdenv)

let framework = M20261206010000_create_signed_url_consumption.migration
let tables () = M.manifest (M.entries Demo_data.App_migrations.manifest @ [framework])
let seeded () = M.manifest (M.entries (tables ()) @ [M20261206010001_seed_fixture_slots.migration])
let bench () = M.manifest (M.entries (seeded ()) @ [M20261206010002_seed_bench_slot.migration])

let migration_config () = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ())

let with_pool ?(uri = "FRAMEWORK_TEST_SIGNED_URI") env f =
  let config = ok (Pg.Config.runtime ~max_connections:2 ~checkout_timeout:5.0
    ~uri:(Sys.getenv uri) ()) in
  ok (Pg.with_pool ~stdenv:(stdenv env) config f)

let code = function
  | Ok P.Admitted -> "admitted" | Ok P.Replayed -> "replayed"
  | Ok P.Expired -> "expired" | Ok P.Full -> "full"
  | Error e -> "error:" ^ Framework_db.Error.code e

let store_code pool slots = match O.store pool ~slots with
  | Ok _ -> "ok" | Error e -> "error:" ^ Framework_db.Error.code e

let applied_checksum env manifest =
  let rows = migrated (Framework_migrate.Migrator.status ~stdenv:(stdenv env) (migration_config ()) manifest) in
  match List.find_opt (fun (s : Framework_migrate.Migrator.status) -> s.version = M.version framework) rows with
  | Some {checksum; state = Applied _; _} -> checksum
  | _ -> "not-applied"

let () = Eio_main.run @@ fun env -> match Array.to_list Sys.argv |> List.tl with
  | ["migrate"; which] ->
      let manifest = match which with "tables" -> tables () | "seeded" -> seeded () | "bench" -> bench () | _ -> invalid_arg which in
      ignore (migrated (Framework_migrate.Migrator.up ~stdenv:(stdenv env) (migration_config ()) manifest));
      print_endline "migrated"
  | [("consume" | "consume-proxy") as mode; slot; digest; offset] ->
      (* [consume-proxy] reaches the server through the test's acknowledgement gate. *)
      let uri = if mode = "consume" then "FRAMEWORK_TEST_SIGNED_URI" else "FRAMEWORK_TEST_SIGNED_ACK_URI" in
      with_pool ~uri env (fun pool ->
        let store = ok (O.store pool ~slots:["fixture.once.a", 1L; "fixture.once.b", 2L; "fixture.once.c", 3L]) in
        let now = Int64.of_float (Unix.gettimeofday ()) in
        print_endline (code (P.consume store ~slot:(Int64.of_string slot) ~digest
          ~expires:(Int64.add now (Int64.of_string offset))));
        Ok ())
  | "store" :: pairs ->
      with_pool env (fun pool ->
        let slots = List.map (fun p -> match String.split_on_char '=' p with
          | [n; s] -> n, Int64.of_string s | _ -> invalid_arg "pair") pairs in
        print_endline (store_code pool slots);
        Ok ())
  | ["cycle"] ->
      (* Only the framework migration is reversible; the application seed is immutable history. *)
      let config = migration_config () in
      let before = applied_checksum env (tables ()) in
      assert (before = M.checksum framework);
      ignore (migrated (Framework_migrate.Migrator.rollback ~steps:1 ~stdenv:(stdenv env) config (tables ())));
      assert (applied_checksum env (tables ()) = "not-applied");
      (* With the tables gone, store construction must fail closed. *)
      let closed = with_pool env (fun pool -> Ok (store_code pool ["fixture.once.a", 1L])) in
      ignore (migrated (Framework_migrate.Migrator.up ~stdenv:(stdenv env) config (tables ())));
      let after = applied_checksum env (tables ()) in
      Printf.printf "cycled %s %s\n" closed (if after = before then "stable" else "changed")
  | _ -> invalid_arg "unknown store fixture mode"
