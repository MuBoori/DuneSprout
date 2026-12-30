open Framework_http_internal
open Browser_fixture_contract
val issue : Scope.t -> delivery -> issue_target -> session -> csrf -> Reply.browser_renderer
val form : Scope.t -> delivery -> B.form_result -> B.form_document -> csrf -> Reply.browser_renderer
