type inbox = Notice_capability.inbox
type marker = Notice_capability.marker
type sender = Notice_capability.sender
type id = Notice_capability.id
type request_id = Notice_capability.request_id
type content = Notice_capability.content = Summary_ready | Announcement_available
type filter = Notice_capability.filter = All | Unread_only | Read_only
type state = Notice_capability.state = Unread | Read
type error = Notice_capability.error = Denied | Invalid_input | Closed | Full | Conflict | Commit_unknown | Indeterminate | Unavailable
type item = Notice_capability.item = { id : id; content : content; state : state }
type page = Notice_capability.page = { items : item list; next : id option }

let id_of_string = Notice_capability.id_of_string
let id_to_string = Notice_capability.id_to_string
let request_id_of_string = Notice_capability.request_id_of_string
let list = Notice_capability.list
let get = Notice_capability.get
let mark_read = Notice_capability.mark_read
let publish = Notice_capability.publish
let publication = Notice_capability.publication
