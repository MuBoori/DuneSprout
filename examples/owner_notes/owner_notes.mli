(** Owner-private persistence for a reviewed application. Keys and revisions
    are selectors only. Every operation derives ownership from the live grant. *)
type body
type note = private {id:int64; revision:int64; body:string}
type key
val max_body_bytes : int
val body : string -> body option
val key : id:string -> revision:string -> key option

(** Whether this snapshot has a successor revision. The write still
    checks the live grant, owner and current revision. *)
val can_update : note -> bool
val list : pool:Framework_db.Postgres.pool -> Account_service.Recipient.read Account_service.Recipient.grant ->
  (note list, Framework_db.Error.t) result
val create : pool:Framework_db.Postgres.pool -> Account_service.Recipient.change Account_service.Recipient.grant ->
  body -> (unit, Framework_db.Error.t) result
val update : pool:Framework_db.Postgres.pool -> Account_service.Recipient.change Account_service.Recipient.grant ->
  key -> body -> (unit, Framework_db.Error.t) result
val remove : pool:Framework_db.Postgres.pool -> Account_service.Recipient.change Account_service.Recipient.grant ->
  key -> (unit, Framework_db.Error.t) result
