(* Reviewed audit-store migration: audit store v2 (agent-dev-03).

   The head records the installation identity (the 32-hex trace of the
   position-1 installation entry), its environment and the operator key pin
   ([Framework_grant.key_pin]). All three are set together by the installing
   or upgrading transaction, and the writer has no UPDATE on them. Entries
   gain their message version (existing rows are v1) and the grant they
   record, and the effect kinds widen to the four v2 labels. The use table
   holds one row per consumed grant use, inserted in the same transaction as
   the entry that consumed it; the writer can insert and read only the grant
   column. Irreversible: the pins and uses are part of the store's history. *)
open Framework_db
module Q = Query
module S = Schema
module T = Sql_type

let label name version labels =
  match T.Enum.make ~name ~version (List.hd labels) (List.tl labels) with
  | Ok enum -> enum
  | Error _ -> invalid_arg "audit label set"
let stored enum text =
  match T.Enum.of_storage enum text with Ok v -> v | Error _ -> invalid_arg "audit label"

type environment_label
type effect_kind_label
let environment : environment_label T.Enum.t =
  label "fw_audit_environment" 1 ["production"; "development"; "test"]
let effect_kind : effect_kind_label T.Enum.t =
  label "fw_audit_effect_kind" 2 ["database_write"; "workspace_write"; "database_read"; "external_effect"]
let number = T.int64
let text bytes = T.text ~max_bytes:bytes ()

let head = Q.table "fw_audit_head"
let installation = Q.column head "installation" (T.option (text 32))
let installation_environment = Q.column head "installation_environment" (T.option (T.Enum.scalar environment))
let operator_pin = Q.column head "operator_key_fingerprint" (T.option (text 96))

let entry = Q.table "fw_audit_entry"
let position = Q.column entry "position" number
let effect_column = Q.column entry "effect_kind" (T.Enum.scalar effect_kind)
let message_version = Q.column entry "message_version" number
let grant = Q.column entry "grant" (T.option (text 32))
let grant_key = Q.column entry "grant_key" (T.option (text 32))

let uses = Q.table "fw_operator_grant_use"
let use_grant = Q.column uses "grant" (text 32)
let use_ordinal = Q.column uses "ordinal" number
let use_position = Q.column uses "position" number

(* The membership check PostgreSQL named for the logging-03 effect_kind
   column (its second inline CHECK). Only the name is used, to drop it. *)
let old_effect_labels = S.Check.(make ~name:"fw_audit_entry_effect_kind_check1"
  (or_ (value effect_column Eq (stored effect_kind "database_write"))
     (value effect_column Eq (stored effect_kind "workspace_write"))))

let migration = Framework_migrate.Migration.create ~version:"20261208120000" ~name:"add_operator_grants"
  ~up:S.Check.[
    S.add_columns head (S.column "installation" (T.option (text 32)))
      [S.column "installation_environment" (T.option (T.Enum.scalar environment));
       S.column "operator_key_fingerprint" (T.option (text 96))];
    (* All three or none: a v1 store has none until audit:upgrade. *)
    add (make ~name:"fw_audit_head_installation"
      (or_ (and_ (is_null installation) (and_ (is_null installation_environment) (is_null operator_pin)))
         (and_ (is_not_null installation)
            (and_ (is_not_null installation_environment) (is_not_null operator_pin)))));
    S.add_columns entry (S.Default.column message_version 1L)
      [S.column "grant" (T.option (text 32)); S.column "grant_key" (T.option (text 32))];
    add (make ~name:"fw_audit_entry_message_version"
      (or_ (and_ (value message_version Eq 1L) (and_ (is_null grant) (is_null grant_key)))
         (value message_version Eq 2L)));
    add (make ~name:"fw_audit_entry_grant"
      (or_ (and_ (is_null grant) (is_null grant_key)) (and_ (is_not_null grant) (is_not_null grant_key))));
    drop old_effect_labels;
    add (make ~name:"fw_audit_entry_effect_kind"
      (or_ (or_ (value effect_column Eq (stored effect_kind "database_write"))
                (value effect_column Eq (stored effect_kind "workspace_write")))
         (or_ (value effect_column Eq (stored effect_kind "database_read"))
                (value effect_column Eq (stored effect_kind "external_effect")))));
    S.create_table uses [
      S.column "grant" (text 32);
      S.column "ordinal" number;
      S.column "position" number;
    ];
    add (make ~name:"fw_operator_grant_use_ordinal"
      (and_ (value use_ordinal Ge 1L) (value use_ordinal Le 1440L)));
    S.Unique.add (S.Unique.make ~name:"fw_operator_grant_use_grant_ordinal" use_grant [S.Field use_ordinal]);
    S.Unique.add (S.Unique.make ~name:"fw_operator_grant_use_position" use_position []);
    S.Foreign_key.add (S.Foreign_key.required ~name:"fw_operator_grant_use_entry" use_position
      ~parent:(Q.Key.unique position));
  ]
  ~down:None
