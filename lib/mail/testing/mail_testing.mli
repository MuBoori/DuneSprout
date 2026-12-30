(** Explicit test-only transport. Retains up to eight complete messages in
    memory. The sender closes on return or exception. Only the caller of this
    scope receives the captured bytes. *)
val with_capture : capacity:int -> (Framework_mail.sender -> 'a) ->
  ('a * string list, [ `Invalid_capacity ]) result

(** Assertions over one captured message. Each parses the framework's MIME
    form (headers, nested multipart alternative and mixed parts, base64 text
    and HTML bodies) and returns a closed category. No result contains
    message bytes. Input that is not a framework-composed message is
    [Malformed]. *)
type assertion = Malformed | Subject_mismatch | Recipient_mismatch | Link_mismatch

(** The decoded subject equals the expected text exactly. *)
val expect_subject : string -> string -> (unit, assertion) result

(** The [To] header contains the expected mailbox, compared after the
    facade's normalization. An invalid expected mailbox is a mismatch. *)
val expect_recipient : string -> string -> (unit, assertion) result

(** A link in a text or HTML body part (attachments excluded) has exactly
    this root-relative path. Text links are absolute [http] or [https] URLs;
    HTML links are [href] attribute values. Query and fragment are ignored. *)
val expect_link_path : string -> string -> (unit, assertion) result
