(* Reviewed schema for the framework operator audit. Creates the signed entry
   table and the single head row's table only. The installation seeds the head
   with its capacity in its own reviewed migration
   ([Framework_audit_postgres.provision]). The database bounds lengths, closed
   labels and numeric ranges. Field formats are checked by the canonical v1
   codec on append and on verification. *)
open Framework_db
module Q = Query
module S = Schema
module T = Sql_type

let label name labels =
  match T.Enum.make ~name ~version:1 (List.hd labels) (List.tl labels) with
  | Ok enum -> enum
  | Error _ -> invalid_arg "audit label set"
let stored enum text =
  match T.Enum.of_storage enum text with Ok v -> v | Error _ -> invalid_arg "audit label"

type effect_kind_label
type environment_label
type phase_label
type outcome_label
let effect_kind : effect_kind_label T.Enum.t =
  label "fw_audit_effect_kind" ["database_write"; "workspace_write"]
let environment : environment_label T.Enum.t =
  label "fw_audit_environment" ["production"; "development"; "test"]
let phase : phase_label T.Enum.t = label "fw_audit_phase" ["intent"; "outcome"]
let outcome : outcome_label T.Enum.t =
  label "fw_audit_outcome" ["succeeded"; "failed"; "fatal"; "interrupted"; "refused"]
let number = T.int64
let text bytes = T.text ~max_bytes:bytes ()

let entry = Q.table "fw_audit_entry"
let head = Q.table "fw_audit_head"
let position = Q.column entry "position" number
let time = Q.column entry "time_ms" number
let phase_column = Q.column entry "phase" (T.Enum.scalar phase)
let outcome_column = Q.column entry "outcome" (T.option (T.Enum.scalar outcome))
let code = Q.column entry "code" (T.option (text 64))
let exit_status = Q.column entry "exit_status" (T.option number)
let head_id = Q.column head "id" number
let head_position = Q.column head "position" number
let capacity = Q.column head "capacity" number
let last_signature = Q.column head "last_signature" (T.option (text 4412))
let last_time = Q.column head "last_time_ms" number
let max_time = 253402300799999L

let migration = Framework_migrate.Migration.create
  ~version:"20261207010000" ~name:"create_operator_audit"
  ~up:S.Check.[
    S.create_table head [
      S.key_column (Q.Key.unique head_id);
      S.column "position" number;
      S.column "capacity" number;
      S.column "last_signature" (T.option (text 4412));
      S.column "last_time_ms" number;
    ];
    add (make ~name:"fw_audit_head_single" (value head_id Eq 1L));
    add (make ~name:"fw_audit_head_capacity" (and_ (value capacity Ge 1L) (value capacity Le 1048576L)));
    add (make ~name:"fw_audit_head_position"
      (and_ (value head_position Ge 0L) (columns head_position Le capacity)));
    add (make ~name:"fw_audit_head_time" (and_ (value last_time Ge 0L) (value last_time Le max_time)));
    add (make ~name:"fw_audit_head_genesis"
      (or_ (and_ (value head_position Eq 0L) (and_ (is_null last_signature) (value last_time Eq 0L)))
         (and_ (value head_position Gt 0L) (is_not_null last_signature))));
    S.create_table entry [
      S.key_column (Q.Key.unique position);
      S.column "time_ms" number;
      S.column "application" (text 64);
      S.column "version" (text 64);
      S.column "operation" (text 64);
      S.column "effect_kind" (T.Enum.scalar effect_kind);
      S.column "environment" (T.Enum.scalar environment);
      S.column "phase" (T.Enum.scalar phase);
      S.column "outcome" (T.option (T.Enum.scalar outcome));
      S.column "code" (T.option (text 64));
      S.column "exit_status" (T.option number);
      S.column "trace" (text 32);
      S.column "login" (text 63);
      S.column "key_id" (text 32);
      S.column "signature" (text 4412);
    ];
    add (make ~name:"fw_audit_entry_position" (and_ (value position Ge 1L) (value position Le 1048576L)));
    add (make ~name:"fw_audit_entry_time" (and_ (value time Ge 0L) (value time Le max_time)));
    add (make ~name:"fw_audit_entry_exit"
      (or_ (is_null exit_status)
         (and_ (value exit_status Ge (Some 0L)) (value exit_status Le (Some 255L)))));
    (* An intent has no outcome, code or status; an outcome has both. *)
    add (make ~name:"fw_audit_entry_phase"
      (or_ (and_ (value phase_column Eq (stored phase "intent"))
              (and_ (is_null outcome_column) (and_ (is_null code) (is_null exit_status))))
         (and_ (value phase_column Eq (stored phase "outcome"))
              (and_ (is_not_null outcome_column) (is_not_null exit_status)))));
    (* Failed, refused and interrupted outcomes carry a code; the others none. *)
    add (make ~name:"fw_audit_entry_code"
      (or_ (is_null outcome_column)
         (or_ (and_ (or_ (value outcome_column Eq (Some (stored outcome "succeeded")))
                         (value outcome_column Eq (Some (stored outcome "fatal"))))
                    (is_null code))
              (and_ (or_ (value outcome_column Eq (Some (stored outcome "failed")))
                         (or_ (value outcome_column Eq (Some (stored outcome "refused")))
                              (value outcome_column Eq (Some (stored outcome "interrupted")))))
                    (is_not_null code)))));
  ]
  ~down:(Some [S.drop_table entry; S.drop_table head])
