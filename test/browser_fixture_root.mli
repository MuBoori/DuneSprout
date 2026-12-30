open Framework_http_internal
module C = Browser_fixture_contract
val with_runtime : domain_mgr:_ Eio.Domain_manager.t ->
  (Framework_crypto.runtime -> ('a, Framework_crypto.Error.t) result) -> ('a, Framework_crypto.Error.t) result
val delivery : Framework_crypto.runtime -> Scope.t -> C.delivery
val issue_redirect : C.action
val issue_form : C.action
val clear : C.action
val read : string -> C.action
val route : Framework_crypto.runtime -> name:string -> path:string -> ?delivery:(Scope.t -> C.delivery) ->
  ?mint_session:(unit -> (C.session, Framework_crypto.Error.t) result) ->
  ?mint_csrf:(unit -> (C.csrf, Framework_crypto.Error.t) result) ->
  ?outcome:C.outcome -> ?choice:Browser_fixture_controller.choice -> ?on_attempt:(unit -> unit) ->
  ?on_candidates:(C.session -> C.csrf -> unit) -> C.action -> Contract.route
val application : Framework_crypto.runtime -> Contract.t
