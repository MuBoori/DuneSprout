(** The application sees only operations for a recipient already authorized by
    trusted composition. IDs identify notices within that recipient's inbox. *)
type inbox = Notice_capability.inbox
type marker = Notice_capability.marker
type sender = Notice_capability.sender
type id = Notice_capability.id
type request_id = Notice_capability.request_id
type content = Notice_capability.content = Summary_ready | Announcement_available
type filter = Notice_capability.filter = All | Unread_only | Read_only
type state = Notice_capability.state = Unread | Read
type error = Notice_capability.error = Denied | Invalid_input | Closed | Full | Conflict | Commit_unknown | Indeterminate | Unavailable
type item = Notice_capability.item = private { id : id; content : content; state : state }
type page = Notice_capability.page = private { items : item list; next : id option }

val id_of_string : string -> id option
val id_to_string : id -> string
val request_id_of_string : string -> request_id option
val list : inbox -> filter -> before:id option -> limit:int -> (page, error) result
val get : inbox -> id -> (item option, error) result
val mark_read : marker -> id -> (unit, error) result
val publish : sender -> request_id -> content -> (id, error) result
val publication : sender -> request_id -> content -> (id option, error) result
