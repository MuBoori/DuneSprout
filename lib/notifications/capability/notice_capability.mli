type inbox
type marker
type sender
type id
type request_id
type content = Summary_ready | Announcement_available
type filter = All | Unread_only | Read_only
type state = Unread | Read
type error = Denied | Invalid_input | Closed | Full | Conflict | Commit_unknown | Indeterminate | Unavailable
type item = { id : id; content : content; state : state }
type page = { items : item list; next : id option }

val id_of_string : string -> id option
val id_to_string : id -> string
val request_id_of_string : string -> request_id option
val list : inbox -> filter -> before:id option -> limit:int -> (page, error) result
val get : inbox -> id -> (item option, error) result
val mark_read : marker -> id -> (unit, error) result
val publish : sender -> request_id -> content -> (id, error) result
val publication : sender -> request_id -> content -> (id option, error) result

val fresh_id : Framework_crypto.runtime -> (id, error) result
val request_id_to_string : request_id -> string
val encode : content -> string
val decode : string -> content option

(** Owner callbacks must revalidate the live account and perform their operation
    in the same database transaction. Handles close on return or exception. *)
val with_inbox : get:(id -> (item option,error) result) ->
  list:(filter -> before:id option -> limit:int -> (page,error) result) -> (inbox -> 'a) -> 'a
val with_marker : mark_read:(id -> (unit,error) result) -> (marker -> 'a) -> 'a
val with_sender : publish:(request_id -> content -> (id,error) result) ->
  publication:(request_id -> content -> (id option,error) result) -> (sender -> 'a) -> 'a
