(** Test application. A draft may be submitted once. Only its current
    owner can see whether that submission has a durable receipt. *)
module G = Account_service.Recipient

type view =
  | Editable of { id : int64; revision : int64; body : string }
  | Read_only of string
  | Submitted of { body : string; received : bool }

type edit
val edit : string -> edit option
val list : pool:Framework_db.Postgres.pool -> G.read G.grant ->
  (view list, Framework_db.Error.t) result
val submit : pool:Framework_db.Postgres.pool -> G.change G.grant ->
  id:int64 -> revision:int64 -> edit -> (unit, Framework_db.Error.t) result
