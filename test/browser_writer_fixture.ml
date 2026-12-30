(* Uninstalled synthetic fixture for browser request delivery. *)
open Framework_http_internal
module B = Reply.Browser_output
let entry = Reply.with_browser_entry
let issue = Reply.after_confirmed_issue
let clear = Reply.after_confirmed_clear
let layout = Option.get (B.layout ~title:"Synthetic" ~introduction:"Fixture")
let read value = B.private_read (B.private_detail layout (Option.get (B.projection value)))
let login, target =
  let destination role name path =
    let path = Result.get_ok (Framework_core.Safe_url.of_string path) in
    Result.get_ok (Declaration.browser_destination ~role ~name ~path) in
  let login = destination Login_post "fixture.login" "/fixture/login" in
  let target = destination Redirect_get "fixture.detail" "/fixture/detail" in
  Option.get (B.login_action login), Option.get (B.clean_target target)
let csrf = Option.get (B.csrf_value (String.make 43 'A'))
let pair = B.pair (Option.get (B.session_value (String.make 42 'B' ^ "A"))) csrf
let issued () = B.issued_redirect target pair
let issued_form () = B.new_session_form (B.login_form layout login) pair
let cleared () = B.cleared_redirect target
let form result = B.clean_form result (B.login_form layout login) csrf

module Frame : sig
  type scenario = Issue | Missing | Unavailable
  val with_frame : scenario -> Scope.t -> (unit -> Reply.t) -> Reply.t
  val snapshot : Scope.t -> scenario
end = struct
  type scenario = Issue | Missing | Unavailable
  type frame = { scope : Scope.t; mutable input : scenario option }
  let key : frame Eio.Fiber.key = Eio.Fiber.create_key ()

  let with_frame scenario scope run =
    Reply.check_browser_entry scope;
    let frame = { scope; input = Some scenario } in
    Eio.Fiber.with_binding key frame (fun () ->
      Fun.protect run ~finally:(fun () -> frame.input <- None))

  let snapshot scope =
    Reply.check_browser_entry scope;
    match Eio.Fiber.get key with
    | Some {scope = owner; input = Some input} when owner == scope -> input
    | _ -> raise Scope.Invalid_scope
end
