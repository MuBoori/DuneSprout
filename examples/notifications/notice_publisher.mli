type t
val bind : pool:Framework_db.Postgres.pool -> runtime:Framework_crypto.runtime -> Queue_bootstrap.registry ->
  (t,Queue_bootstrap.registry_error) result
val with_sender : t -> Account_service.Recipient.change Account_service.Recipient.grant ->
  (Framework_notifications.sender -> 'a) -> 'a

(** Owner-scoped observation of a request's content consistency. No event,
    job, delivery, reservation or inbox mutation is attempted. *)
val allows_content : t -> Account_service.Recipient.read Account_service.Recipient.grant ->
  Framework_notifications.request_id -> Framework_notifications.content ->
  (bool, Framework_notifications.error) result

val fresh_request : t -> (Framework_notifications.request_id,Framework_notifications.error) result
