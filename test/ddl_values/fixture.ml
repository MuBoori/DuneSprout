open Framework_db
open Framework_migrate
module D = Schema.Default
module C = Schema.Check
module R = Migrator
let db = function Ok v -> v | Error e -> failwith (Error.message e)
let get = function Ok v -> v | Error e -> failwith (R.message e)
let table = Query.table "inventory"
let field name scalar = Query.column table name scalar
let number name = field name Sql_type.int64
let quantity = number "quantity"
let capacity = number "capacity"
let reserve = field "reserve" (Sql_type.option Sql_type.int64)
let utf8 = Sql_type.text ~max_bytes:96 ()
let label = field "label" utf8
let tag = field "tag" (Sql_type.option utf8)
let marker = {|O'Brien \ draft
雪 🙂|}
let slot = field "slot" Sql_type.int
let timestamp = field "expires_ms" Db_time.scalar
let instant = db (Db_time.of_epoch_ms 253402300799999L)

let rule bound = C.make ~name:"inventory_limits"
    (C.and_ (C.value quantity Ge bound) (C.columns quantity Le capacity))
let tags = C.make ~name:"inventory_tags" (C.or_ (C.is_null tag)
    (C.and_ (C.is_not_null tag) (C.value tag Eq (Some marker))))
let reserves = C.make ~name:"inventory_reserves" (C.value reserve Ge (Some 0L))
let migrate n name up down =
  Migration.create ~version:(Printf.sprintf "%014d" n) ~name ~up ~down:(Some down)

let initial = migrate 1 "inventory" [Schema.create_table table [
    Schema.id "id"; D.column quantity 2L; D.column capacity 10L; D.column label marker;
    D.column tag None; D.column reserve (Some 3L); D.column timestamp instant;
    D.column (field "active" Sql_type.bool) true; D.column (number "lower") Int64.min_int;
    D.column (number "upper") Int64.max_int]] [Schema.drop_table table]

let stage ?(validation=`After_backfill) bound = migrate 2 "stage_limits"
    [D.set quantity 4L; D.set label "later"; D.drop reserve;
     Schema.add_column table (D.column slot 7); C.add ~validation (rule bound); C.add tags; C.add reserves]
    [C.drop reserves; C.drop tags; C.drop (rule bound); Schema.drop_column slot;
     D.set reserve (Some 3L); D.set label marker; D.set quantity 2L]
let validate = migrate 3 "validate_limits" [C.validate (rule 0L)]
    [C.drop (rule 0L); C.add ~validation:`After_backfill (rule 0L)]
let manifest steps = Migration.manifest steps
let staged = manifest [initial;stage 0L]
let full = manifest [initial;stage 0L;validate]

let definitions () =
  let invalid thunk = match thunk () with exception Invalid_argument _ -> () | _ -> failwith "invalid DDL accepted" in
  invalid (fun () -> D.set label (String.make 97 'x'));
  invalid (fun () -> D.column label "nul\000byte");
  invalid (fun () -> C.value label Eq "\255");
  invalid (fun () -> C.value tag Eq None);
  invalid (fun () -> C.columns quantity Eq (Query.column (Query.table "other") "quantity" Sql_type.int64));
  invalid (fun () -> C.columns label Eq (field "other_label" (Sql_type.text ~max_bytes:95 ())));
  invalid (fun () -> C.or_ (C.value quantity Ge 0L)
      (C.value (Query.column (Query.table "other") "quantity" Sql_type.int64) Ge 0L));
  invalid (fun () -> C.make ~name:"bad name" (C.is_null tag));
  let leaf = C.value quantity Ge 0L in
  let sixty_four = List.fold_left (fun acc _ -> C.and_ acc leaf) leaf (List.init 63 Fun.id) in
  invalid (fun () -> C.or_ sixty_four leaf);
  let large = C.value (field "payload" (Sql_type.text ~max_bytes:65536 ())) Eq (String.make 65536 '\001') in
  invalid (fun () -> C.and_ large large);
  assert (Migration.checksum (stage 0L) = Migration.checksum (stage 0L));
  assert (Migration.checksum (stage 0L) <> Migration.checksum (stage 1L));
  assert (Migration.checksum (stage 0L) <> Migration.checksum (stage ~validation:`Immediately 0L));
  assert (Migration.checksum (migrate 1 "defaults" [D.set label "a"] [D.drop label]) <>
          Migration.checksum (migrate 1 "defaults" [D.set label "b"] [D.drop label]))

let () = Eio_main.run @@ fun env ->
  definitions ();
  let config = db (Postgres.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let up m = R.up ~stdenv config m in
  let refuse = function Error (R.Database _) -> () | _ -> failwith "expected rejected stored data" in
  match Sys.argv.(1) with
  | "initial" -> ignore (get (up (manifest [initial])))
  | "immediate" -> refuse (up (manifest [initial;stage ~validation:`Immediately 0L]))
  | "stage" -> ignore (get (up staged))
  | "blocked-validation" -> refuse (up full)
  | "validate" -> ignore (get (up full))
  | "rollback" -> ignore (get (R.rollback ~steps:1 ~stdenv config full))
  | "drift" -> (match up (manifest [initial;stage 1L]) with Error (R.Drift _) -> () | _ -> failwith "expected drift")
  | _ -> invalid_arg "unknown operation"
