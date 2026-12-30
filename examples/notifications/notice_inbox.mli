(** Reviewed account composition holds the authorization locks for [recipient_id]
    on this transaction before invoking an inbox operation. *)
open Framework_db
module N := Framework_notifications
val list : Postgres.Work.access -> recipient_id:int64 -> N.filter -> before:N.id option -> limit:int ->
  (N.page, Error.t) result
val numbered : Postgres.Work.access -> recipient_id:int64 -> Query.Pagination.request ->
  (N.item Query.Pagination.simple, Error.t) result
val get : Postgres.Work.access -> recipient_id:int64 -> N.id -> (N.item option, Error.t) result
val mark_read : Postgres.Work.access -> recipient_id:int64 -> N.id -> (unit, Error.t) result
