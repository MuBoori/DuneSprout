open Framework_http_internal
module B = Reply.Browser_output
module Session = Framework_crypto.Purpose(struct let name = "fixture.session" end)()
module Csrf = Framework_crypto.Purpose(struct let name = "fixture.csrf" end)()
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

type origin = {scope : Scope.t; action : action; predecessor : session}
type frame = {origin : origin; delivery : delivery; outcome : outcome; on_attempt : unit -> unit;
              mutable reserved : Reply.reservation option; mutable attempted : bool}
type evidence = {origin : origin; attempt : Reply.reservation}
type committed_issue = Issued of evidence * session * csrf
type committed_clear = Cleared of evidence * session
let key : frame option ref Eio.Fiber.key = Eio.Fiber.create_key ()

let with_frame scope action ~predecessor ~delivery ~outcome ~on_attempt run =
  Reply.check_browser_entry scope;
  let frame = ref (Some {origin = {scope; action; predecessor}; delivery; outcome; on_attempt;
                         reserved = None; attempted = false}) in
  Eio.Fiber.with_binding key frame (fun () -> Fun.protect run ~finally:(fun () -> frame := None))

let current scope =
  Reply.check_browser_entry scope;
  match Eio.Fiber.get key with
  | Some {contents = Some f} when f.origin.scope == scope -> f
  | _ -> raise Scope.Invalid_scope

let scoped_delivery scope = (current scope).delivery

let stage scope operation =
  let frame = current scope in
  Reply.stage_browser scope (fun attempt ->
    frame.reserved <- Some attempt;
    Fun.protect (fun () -> operation attempt) ~finally:(fun () -> frame.reserved <- None))

let check_reserved frame attempt =
  match frame.reserved with
  | Some active when active == attempt -> ()
  | _ -> raise Scope.Invalid_scope

let confirm frame attempt receipt =
  check_reserved frame attempt;
  if frame.attempted then raise Scope.Invalid_scope;
  frame.attempted <- true;
  frame.on_attempt ();
  if current frame.origin.scope != frame then raise Scope.Invalid_scope;
  check_reserved frame attempt;
  match frame.outcome with
  | Rolled_back -> Error Reply.Conflict
  | Unknown -> Error Reply.Unavailable
  | Confirmed -> Ok (receipt {origin = frame.origin; attempt})

let issue scope attempt session csrf =
  let frame = current scope in
  match frame.origin.action with
  | Issue _ -> confirm frame attempt (fun origin -> Issued (origin, session, csrf))
  | _ -> raise Scope.Invalid_scope

let clear scope attempt =
  let frame = current scope in
  match frame.origin.action with
  | Clear _ -> confirm frame attempt (fun origin -> Cleared (origin, frame.origin.predecessor))
  | _ -> raise Scope.Invalid_scope

let checked attempt evidence =
  let frame = current evidence.origin.scope in
  (* Target/template and the specific predecessor are part of the immutable action origin. *)
  if attempt != evidence.attempt || frame.origin != evidence.origin then raise Scope.Invalid_scope;
  frame

let checked_issue attempt (Issued (evidence, session, csrf)) =
  let frame = checked attempt evidence in
  match evidence.origin.action with
  | Issue target -> evidence.origin.scope, frame.delivery, target, session, csrf
  | _ -> raise Scope.Invalid_scope

let checked_clear attempt (Cleared (evidence, session)) =
  let frame = checked attempt evidence in
  if frame.origin.predecessor != session then raise Scope.Invalid_scope;
  match evidence.origin.action with
  | Clear target -> evidence.origin.scope, target
  | _ -> raise Scope.Invalid_scope
