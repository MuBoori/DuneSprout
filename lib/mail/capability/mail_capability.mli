type mailbox
type subject
type date
type html
type attachment
type attachment_kind = Binary | Pdf | Plain_text
type message
type sender
type composition_error = Invalid_recipients | Invalid_text | Invalid_attachments | Output_limit
type delivery_error = Closed | Full | Unavailable | Outcome_unknown

val mailbox : string -> mailbox option
val subject : string -> subject option
val date : unix_seconds:int64 -> date option
val html : title:string -> Framework_view.View.block list -> html
val attachment : name:string -> kind:attachment_kind -> string -> attachment option
val compose : from:mailbox -> to_:mailbox list -> date:date -> subject:subject ->
  ?reply_to:mailbox -> text:string -> ?html:html -> ?attachments:attachment list ->
  unit -> (message, composition_error) result

val issue : (message -> (unit, delivery_error) result) -> sender
val send : sender -> message -> (unit, delivery_error) result
val wire : message -> string
