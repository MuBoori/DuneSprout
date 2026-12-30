module R := Account_service.Recipient
module N := Framework_notifications
val with_inbox : pool:Framework_db.Postgres.pool -> R.read R.grant -> (N.inbox -> 'a) -> 'a
val numbered : pool:Framework_db.Postgres.pool -> R.read R.grant -> Framework_db.Query.Pagination.request ->
  (N.item Framework_db.Query.Pagination.simple, N.error) result
val with_marker : pool:Framework_db.Postgres.pool -> R.change R.grant -> (N.marker -> 'a) -> 'a
