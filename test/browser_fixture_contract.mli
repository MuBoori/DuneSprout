open Framework_http_internal
module B = Reply.Browser_output
module Session : sig type t val value : t Framework_crypto.purpose end
module Csrf : sig type t val value : t Framework_crypto.purpose end
type session = Session.t Framework_crypto.Token.t
type csrf = Csrf.t Framework_crypto.Token.t
type delivery = {
  session_cookie_value : session -> (B.session_value, Framework_crypto.Error.t) result;
  csrf_value : csrf -> (B.csrf_value, Framework_crypto.Error.t) result;
}
type issue_target = Location of B.clean_target | Form of B.form_document
type action = Issue of issue_target | Clear of B.clean_target | Read of B.read_document
            | Clean_form of B.form_result * B.form_document | Redirect of B.clean_target
type outcome = Confirmed | Rolled_back | Unknown
type committed_issue
type committed_clear

val with_frame : Scope.t -> action -> predecessor:session -> delivery:delivery ->
  outcome:outcome -> on_attempt:(unit -> unit) -> (unit -> Reply.t) -> Reply.t
val scoped_delivery : Scope.t -> delivery
val stage : Scope.t -> (Reply.reservation -> (Reply.plan, Reply.terminal_denial) result) ->
  (Reply.t, Reply.terminal_denial) result
val issue : Scope.t -> Reply.reservation -> session -> csrf ->
  (committed_issue, Reply.terminal_denial) result
val clear : Scope.t -> Reply.reservation -> (committed_clear, Reply.terminal_denial) result
val checked_issue : Reply.reservation -> committed_issue -> Scope.t * delivery * issue_target * session * csrf
val checked_clear : Reply.reservation -> committed_clear -> Scope.t * B.clean_target
