module R = Account_service.Recipient
module Pg = Framework_db.Postgres
module N = Framework_notifications
let error : Framework_db.Error.t -> N.error = function
  | Not_found -> Denied
  | Closed | Concurrent_use | Nested_transaction | Rollback_only -> Closed
  | Invalid_data -> Indeterminate
  | Commit_unknown -> Commit_unknown
  | Invalid_config | Unsafe_role | Busy | Timeout | Conflict | Database | Unsupported_version -> Unavailable

let operation ~pool grant f =
  R.run grant (fun work ->
    R.with_owner ~pool ~work grant (fun ~recipient_id ->
      Pg.Work.with_access ~pool work (fun access -> f access ~recipient_id)))
  |> Result.map_error error

let with_inbox ~pool grant =
  let get id = operation ~pool grant (fun access ~recipient_id -> Notice_inbox.get access ~recipient_id id) in
  let list filter ~before ~limit = operation ~pool grant (fun access ~recipient_id ->
    Notice_inbox.list access ~recipient_id filter ~before ~limit) in
  Notice_capability.with_inbox ~get ~list

let numbered ~pool grant request =
  operation ~pool grant (fun access ~recipient_id -> Notice_inbox.numbered access ~recipient_id request)

let with_marker ~pool grant =
  Notice_capability.with_marker ~mark_read:(fun id ->
    operation ~pool grant (fun access ~recipient_id -> Notice_inbox.mark_read access ~recipient_id id))
