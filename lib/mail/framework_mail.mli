(** Ordinary applications compose mail and send through an injected capability. *)
type mailbox = Mail_capability.mailbox
type subject = Mail_capability.subject
type date = Mail_capability.date
type html = Mail_capability.html
type attachment = Mail_capability.attachment
type attachment_kind = Mail_capability.attachment_kind = Binary | Pdf | Plain_text
type message = Mail_capability.message
type sender = Mail_capability.sender
type composition_error = Mail_capability.composition_error =
  | Invalid_recipients | Invalid_text | Invalid_attachments | Output_limit
type delivery_error = Mail_capability.delivery_error = Closed | Full | Unavailable | Outcome_unknown

(** Validates the framework's ASCII dot-atom and DNS-name subset. Domain
    spelling is normalized to lowercase. *)
val mailbox : string -> mailbox option

(** A nonempty single line of UTF-8 text up to 256 bytes. *)
val subject : string -> subject option
val date : unix_seconds:int64 -> date option

(** Compose asset-free HTML from the typed, escaping View blocks. *)
val html : title:string -> Framework_view.View.block list -> html

(** At most 131072 in-memory bytes, with an ASCII basename up to 64 bytes.
    The attachment API has no filesystem access. *)
val attachment : name:string -> kind:attachment_kind -> string -> attachment option

(** Up to 32 distinct recipients and four attachments totaling 262144 bytes.
    Text and HTML each have a 65536-byte bound. *)
val compose : from:mailbox -> to_:mailbox list -> date:date -> subject:subject ->
  ?reply_to:mailbox -> text:string -> ?html:html -> ?attachments:attachment list ->
  unit -> (message, composition_error) result

(** Compose an alternative text and HTML body from one registered translation
    and a subject from another. Both messages use the same authored locale.
    The HTML alternative escapes the subject and body as text. Normal MIME
    bounds still apply. Invalid translation arguments, missing declarations
    and invalid rendered subjects return [Invalid_text]. *)
val compose_localized : catalog:Framework_core.Translation.catalog ->
  locale:Framework_core.Translation.locale -> from:mailbox -> to_:mailbox list -> date:date ->
  subject:('subject Framework_core.Translation.message * 'subject) ->
  body:('body Framework_core.Translation.message * 'body) ->
  ?reply_to:mailbox -> ?attachments:attachment list -> unit -> (message, composition_error) result

val send : sender -> message -> (unit, delivery_error) result
