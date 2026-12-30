(* Reviewed audit-store migration: the head pins the installation's signing
   key. [key_fingerprint] is the 96-hex SHA-384 key pin
   ([Framework_audit.key_pin]), set once by audit:install on the installing
   transaction while the head is at position 0. The writer has no UPDATE on
   it, and a head that has advanced past genesis must carry a pin.
   Irreversible: the pin is part of the store's history. *)
open Framework_db
module Q = Query
module S = Schema
module T = Sql_type

let head = Q.table "fw_audit_head"
let position = Q.column head "position" T.int64
let key_fingerprint = Q.column head "key_fingerprint" (T.option (T.text ~max_bytes:96 ()))

let migration = Framework_migrate.Migration.create ~version:"20261207111020" ~name:"add_audit_key_pin"
  ~up:S.Check.[
    S.add_column head (S.column "key_fingerprint" (T.option (T.text ~max_bytes:96 ())));
    add (make ~name:"fw_audit_head_pinned" (or_ (value position Eq 0L) (is_not_null key_fingerprint)));
  ]
  ~down:None
