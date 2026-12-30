open Framework_http_internal
module B := Reply.Browser_output
module Session : sig type t val value : t Framework_crypto.purpose end
module Csrf : sig type t val value : t Framework_crypto.purpose end
type session = Session.t Framework_crypto.Token.t
type csrf = Csrf.t Framework_crypto.Token.t
type delivery = {
  session_cookie_value : session -> (B.session_value, Framework_crypto.Error.t) result;
  csrf_value : csrf -> (B.csrf_value, Framework_crypto.Error.t) result;
}

module Input : sig
  type form_get
  type home_get
  type login_post
  type recipient_read
  type recipient_post_read
  val recipient_json : schema:'a Framework_core.Structured_json.t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (recipient_post_read * 'a, Reply.terminal_denial) result
  type recipient_change
  type 'a protected_form

  (** Bind a pure form schema for both protected POST modes. The capability
      admits up to three application fields with the existing recipient-name
      grammar and reserves [_token]. Bodies are limited to 4096 bytes and
      each decoded application value to 64 bytes. *)
  val protected_form : 'a Framework_core.Validation.t -> 'a protected_form option

  (** The declared names must match the schema exactly, including optional
      fields. Up to eight values, each bounded at declaration to at most 256
      UTF-8 bytes before trimming, 2048 bytes total and 8192 encoded bytes
      including CSRF. Validation can impose narrower constraints. *)
  val declared_form : Framework_core.Recipient_form.Extended.t ->
    'a Framework_core.Validation.t -> 'a protected_form option

  (** Decode the same bounded JSON envelope as [recipient_json] for a
      protected change. A successful decode provides typed input. The
      prepared change still requires session and CSRF verification through
      [Recipient.with_change]. Structural errors have fixed wire responses. *)
  val recipient_json_change : schema:'a Framework_core.Structured_json.t -> Scope.t ->
    Reply.reservation -> Ingress.browser_input -> (recipient_change * 'a, Reply.terminal_denial) result

  val recipient_upload : policy:Framework_core.Multipart.policy -> Scope.t ->
    Reply.reservation -> Ingress.browser_input ->
    (recipient_change * Framework_core.Multipart.upload, Reply.terminal_denial) result
  (** Prepare a bounded upload for [Recipient.with_change]. The prepared
      token still requires account-session CSRF verification. *)

  type recovery_post
  val recovery_post : expected:string list -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (recovery_post, Reply.terminal_denial) result
  val recipient_read : Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (recipient_read, Reply.terminal_denial) result

  (** Declare at most three distinct application names of 1–32 lowercase
      ASCII letters or underscores. The framework handles [_token] separately.
      Each decoded application value is at most 64 bytes. The encoded body
      is at most 4096 bytes. Check the declaration before building with
      [dsprout --check-recipient-form --field title:64 --json].
      See {!Framework_core.Recipient_form}. *)
  val recipient_change : expected:string list -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (recipient_change * (string * string) list, Reply.terminal_denial) result
  type logout_post
  val form_get : Scope.t -> Reply.reservation -> Ingress.browser_input -> (form_get, Reply.terminal_denial) result
  val home_get : Scope.t -> Reply.reservation -> Ingress.browser_input -> (home_get, Reply.terminal_denial) result
  val login_post : Scope.t -> Reply.reservation -> Ingress.browser_input -> (login_post, Reply.terminal_denial) result
  val logout_post : Scope.t -> Reply.reservation -> Ingress.browser_input -> (logout_post, Reply.terminal_denial) result
end

type server
type t
type destinations
type committed_issue
type approved_form
type approved_redirect
type result_form = Issued of committed_issue | Form of approved_form | Redirect of approved_redirect
val create : pool:Framework_db.Postgres.pool -> admission:Admission.t ->
  token_runtime:Framework_crypto.runtime -> password_runtime:Framework_crypto.runtime ->
  dummy:Framework_crypto.Password.record -> (server, Framework_db.Error.t) result
val create_mixed : pool:Framework_db.Postgres.pool -> admission:Admission.t ->
  token_runtime:Framework_crypto.runtime -> password_runtime:Framework_crypto.runtime ->
  dummy_input:Framework_crypto.Password.input -> promote:bool ->
  (server, Framework_db.Error.t) result
type recent_declaration
val enable_recent : purposes:recent_declaration list -> server -> (server, Framework_db.Error.t) result
(** Enable a bounded, unique catalog of reviewed purposes on a separately
    provisioned recent password receipt table. *)

val destinations : login_target:B.clean_target -> home_target:B.clean_target ->
  login_form:B.form_document -> logout_form:B.form_document -> destinations
module Flash : sig
  type notice = Signed_in
end

(** Apply a classified flash to a reviewed account composition. The form is
    released on the first confirmed eligible account page after rotation. *)
val with_login_flash : destinations -> notice:Flash.notice -> form:B.form_document -> destinations

val enter : server -> Scope.t -> destinations -> delivery -> (t -> Reply.t) -> Reply.t
val login_form : t -> Scope.t -> Reply.reservation -> Input.form_get -> (result_form, Reply.terminal_denial) result
val home : t -> Scope.t -> Reply.reservation -> Input.home_get -> (approved_form, Reply.terminal_denial) result
val issue_view : Reply.reservation -> committed_issue -> Scope.t * delivery * B.clean_target * session * csrf
val form_view : Reply.reservation -> approved_form -> Scope.t * delivery * B.form_document * csrf
val redirect_view : Reply.reservation -> approved_redirect -> Scope.t * B.clean_target

type committed_clear
val login : t -> Scope.t -> Reply.reservation -> Input.login_post -> (committed_issue, Reply.terminal_denial) result
val logout : t -> Scope.t -> Reply.reservation -> Input.logout_post -> (committed_clear, Reply.terminal_denial) result
val clear_view : Reply.reservation -> committed_clear -> Scope.t * B.clean_target

(** Recovery forms and submissions require a live anonymous cookie pair.
    Submissions additionally require a matching same-origin CSRF field. *)
module Recovery : sig
  val form : t -> Scope.t -> Reply.reservation -> Input.recipient_read -> B.form_document ->
    (approved_form, Reply.terminal_denial) result
  val submit : t -> Scope.t -> Reply.reservation -> Input.recovery_post ->
    (Admission.peer -> (string * string) list -> ('a, Reply.terminal_denial) result) ->
    ('a, Reply.terminal_denial) result
end

(** Account-specific authorization for reviewed application operations. A grant
    is bound to one request reservation, application pool, fiber and domain.
    The application and account pools must have the same normalized local
    socket and database target. A mismatch is denied before token checks or
    the application callback.
    [run] owns the unit. It checks authorization again after all callback work
    before the outer transaction can commit. *)
module Recipient : sig
  type read
  type change
  type 'mode grant
  val with_reader : pool:Framework_db.Postgres.pool -> t -> Scope.t -> Reply.reservation ->
    Input.recipient_read -> (read grant -> ('a,Reply.terminal_denial) result) ->
    ('a,Reply.terminal_denial) result
  val with_post_reader : pool:Framework_db.Postgres.pool -> t -> Scope.t -> Reply.reservation ->
    Input.recipient_post_read -> (read grant -> ('a,Reply.terminal_denial) result) ->
    ('a,Reply.terminal_denial) result
  val with_change : pool:Framework_db.Postgres.pool -> t -> Scope.t -> Reply.reservation ->
    Input.recipient_change -> (change grant -> ('a,Reply.terminal_denial) result) ->
    ('a,Reply.terminal_denial) result

  (** Admit one bounded URL-encoded form and verify its session and submitted
      CSRF value before decoding the declared schema. Preview receives only
      the read grant and typed input. *)
  val with_form_reader : pool:Framework_db.Postgres.pool -> form:'input Input.protected_form ->
    t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (read grant -> 'input -> ('a,Reply.terminal_denial) result) -> ('a,Reply.terminal_denial) result

  (** As [with_form_reader], but pass a schema rejection to the callback as
      the names of the invalid declared fields. Submitted values and decoder
      messages are omitted. Transport and authorization failures remain
      terminal and never invoke the callback. *)
  val with_form_feedback : pool:Framework_db.Postgres.pool -> form:'input Input.protected_form ->
    t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (read grant -> ('input, string list) result -> ('a,Reply.terminal_denial) result) ->
    ('a,Reply.terminal_denial) result

  (** Decode the same form under the same protected POST checks and issue a
      change grant only to the submission callback. *)
  val with_form_change : pool:Framework_db.Postgres.pool -> form:'input Input.protected_form ->
    t -> Scope.t -> Reply.reservation -> Ingress.browser_input ->
    (change grant -> 'input -> ('a,Reply.terminal_denial) result) -> ('a,Reply.terminal_denial) result

  (** Reviewed extension wiring. On the owner fiber, the charge callback
      receives the live verified grant's positive account ID and database
      binding, and the same policy used for route discovery. *)
  type read_admission
  val read_admission : policy:Framework_http_internal.Declaration.rate_limit ->
    (Framework_http_internal.Declaration.rate_limit ->
      account_authority:Framework_db.Postgres.database_authority ->
      account_id:int64 -> (unit,Reply.terminal_denial) result) ->
    (read_admission,Framework_http_internal.Declaration.error) result
  val limited_read : read_admission -> name:string -> path:Framework_core.Safe_url.t -> policy:string ->
    (('g,'i) Framework_http_internal.Declaration.t, Framework_http_internal.Declaration.error) result
  val admit_read : read_admission -> read grant -> (unit,Reply.terminal_denial) result
  val read_only : change grant -> read grant
  val approve_form : read grant -> B.form_document -> (approved_form,Reply.terminal_denial) result
  val run : 'mode grant -> (Framework_db.Postgres.Unit_of_work.t -> ('a,Framework_db.Error.t) result) ->
    ('a,Framework_db.Error.t) result
  val with_owner : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    'mode grant -> (recipient_id:int64 -> ('a, Framework_db.Error.t) result) ->
    ('a,Framework_db.Error.t) result

  (** Run under the verified recipient lock with the same pool and grant.
      The callback receives the current work and verified owner ID. Return
      errors to roll back. Do not nest another [run] inside the callback. *)
  val run_owned : pool:Framework_db.Postgres.pool -> 'mode grant ->
    (Framework_db.Postgres.Unit_of_work.t -> int64 -> ('a, Framework_db.Error.t) result) ->
    ('a, Framework_db.Error.t) result

  (** Like [run_owned], with one scoped query access. Bind the supplied ID
      on every owner-private query. Use [run_owned] for multiple phases. *)
  val access_owned : pool:Framework_db.Postgres.pool -> 'mode grant ->
    (Framework_db.Postgres.Work.access -> int64 -> ('a, Framework_db.Error.t) result) ->
    ('a, Framework_db.Error.t) result
end

module Recent : sig
  type 'purpose purpose
  module Purpose (_ : sig val id : string end) () : sig
    type t
    val value : t purpose
  end

  type email
  type expiry
  val email : email purpose
  val expiry : expiry purpose
  val declaration : 'purpose purpose -> recent_declaration

  type 'purpose confirmation
  val form : 'purpose purpose -> t -> Scope.t -> Reply.reservation -> Input.recipient_read -> B.form_document ->
    (approved_form, Reply.terminal_denial) result
  val confirm : 'purpose purpose -> t -> Scope.t -> Reply.reservation -> Input.recovery_post ->
    ('purpose confirmation, Reply.terminal_denial) result
  val confirmed_scope : Reply.reservation -> 'purpose confirmation -> Scope.t

  val read_email : t -> Scope.t -> Reply.reservation -> Input.recipient_read ->
    (string, Reply.terminal_denial) result
  val read_expiry : t -> Scope.t -> Reply.reservation -> Input.recipient_read ->
    (string, Reply.terminal_denial) result

  (** A recent grant is purpose-branded and scoped to the verified browser
      request. [with_owner] checks the durable receipt in the same work as
      the protected action. [run] rechecks it before committing. The supplied
      reviewed data role also needs read access to the receipt table. *)
  type ('purpose,'mode) grant
  val with_reader : pool:Framework_db.Postgres.pool -> 'purpose purpose -> t -> Scope.t -> Reply.reservation ->
    Input.recipient_read -> (('purpose,Recipient.read) grant -> ('a, Reply.terminal_denial) result) ->
    ('a, Reply.terminal_denial) result
  val with_change : pool:Framework_db.Postgres.pool -> 'purpose purpose -> t -> Scope.t -> Reply.reservation ->
    Input.recipient_change -> (('purpose,Recipient.change) grant -> ('a, Reply.terminal_denial) result) ->
    ('a, Reply.terminal_denial) result
  val run : ('purpose,'mode) grant ->
    (Framework_db.Postgres.Unit_of_work.t -> ('a, Framework_db.Error.t) result) ->
    ('a, Framework_db.Error.t) result
  val with_owner : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    ('purpose,'mode) grant -> (recipient_id:int64 -> ('a, Framework_db.Error.t) result) ->
    ('a, Framework_db.Error.t) result
end

(** Bootstrap supplies separately credentialed data and issuer pools on the
    same private database. The account identity comes from the live grant.
    Membership and session locks remain held through the data commit. *)
module Shared_tenant : sig
  type binding
  val bind : data:Framework_db.Postgres.pool -> issuer:Framework_db.Postgres.pool ->
    Framework_db.Schema.Tenant_v1.t -> (binding,Framework_db.Error.t) result
  val read : Recipient.read Recipient.grant -> binding -> tenant:int64 ->
    (Framework_db.Postgres.Shared_tenant.read Framework_db.Postgres.Shared_tenant.access ->
      ('a,Framework_db.Error.t) result) -> ('a,Framework_db.Error.t) result

  (** The same reviewed policy supplies discovery and charges only inside a
      live read authority after membership and layout verification. *)
  type read_admission
  val read_admission : policy:Framework_http_internal.Declaration.rate_limit ->
    (Framework_http_internal.Declaration.rate_limit -> Framework_db.Postgres.Shared_tenant.quota_identity ->
      (unit,Reply.terminal_denial) result) -> (read_admission,Framework_http_internal.Declaration.error) result
  val limited_numeric_read : read_admission -> name:string -> prefix:Framework_core.Safe_url.t ->
    parameter:string -> policy:string ->
    ((Framework_http_internal.Declaration.protected_access,'g) Framework_http_internal.Declaration.numeric,
     Framework_http_internal.Declaration.error) result
  val read_with_admission : read_admission -> Recipient.read Recipient.grant -> binding -> tenant:int64 ->
    (Framework_db.Postgres.Shared_tenant.read Framework_db.Postgres.Shared_tenant.access ->
      ('a,Framework_db.Error.t) result) -> ('a,Reply.terminal_denial) result
  val cursor : Recipient.read Recipient.grant -> binding -> tenant:int64 -> policy:string ->
    (int64 * 'p, 'k, 'r) Framework_db.Query.Keyset.t -> 'p ->
    ('r Framework_db.Postgres.Portable_adapter.source -> ('a,Framework_db.Error.t) result) ->
    ('a,Framework_db.Error.t) result
  val change : Recipient.change Recipient.grant -> binding -> tenant:int64 ->
    (Framework_db.Postgres.Shared_tenant.change Framework_db.Postgres.Shared_tenant.access ->
      ('a,Framework_db.Error.t) result) -> ('a,Framework_db.Error.t) result
  type relations
  val bind_relations : data:Framework_db.Postgres.pool -> issuer:Framework_db.Postgres.pool ->
    Framework_db.Relation.packed list -> (relations,Framework_db.Error.t) result
  val relations : max_queries:int -> Recipient.read Recipient.grant -> relations -> tenant:int64 ->
    (Framework_db.Postgres.Relations.access -> ('a,Framework_db.Error.t) result) -> ('a,Framework_db.Error.t) result
  type ('s,'t,'v) change_set
  val bind_change : data:Framework_db.Postgres.pool -> issuer:Framework_db.Postgres.pool ->
    ('s,'t,'v) Framework_db.Relation.Change.t -> (('s,'t,'v) change_set,Framework_db.Error.t) result
  val update : Recipient.change Recipient.grant -> ('s,'t,'v) change_set -> tenant:int64 ->
    source:'s Framework_db.Relation.key -> targets:'t Framework_db.Relation.key list ->
    expected:'v -> replacement:'v -> (Framework_db.Relation.Change.outcome,Framework_db.Error.t) result
  type ('m,'v) versioned
  val bind_versioned : data:Framework_db.Postgres.pool -> issuer:Framework_db.Postgres.pool ->
    ?hooks:(Framework_db.Postgres.Shared_tenant.change Framework_db.Postgres.Shared_tenant.access,'m,'v)
      Framework_db.Versioned_model.hooks ->
    ('m,'v) Framework_db.Versioned_model.t -> (('m,'v) versioned,Framework_db.Error.t) result
  val versioned_find : ?scope:'m Framework_db.Versioned_model.read_scope -> Recipient.read Recipient.grant -> ('m,'v) versioned -> tenant:int64 ->
    'm Framework_db.Relation.key -> (('m,'v) Framework_db.Versioned_model.snapshot option,Framework_db.Error.t) result
  val versioned_find_with_visibility : ?scope:'m Framework_db.Versioned_model.read_scope -> visibility:Framework_db.Versioned_model.visibility ->
    Recipient.read Recipient.grant -> ('m,'v) versioned -> tenant:int64 -> 'm Framework_db.Relation.key ->
    (('m,'v) Framework_db.Versioned_model.snapshot option,Framework_db.Error.t) result
  val versioned_find_projected : ?scope:'m Framework_db.Versioned_model.read_scope ->
    Recipient.read Recipient.grant -> ('m,'v) versioned -> tenant:int64 ->
    ('m,'r) Framework_db.Versioned_model.projection -> 'm Framework_db.Relation.key ->
    ('r option,Framework_db.Error.t) result
  val versioned_restore : Recipient.change Recipient.grant -> ('m,'v) versioned -> tenant:int64 ->
    ('m,'v) Framework_db.Versioned_model.snapshot ->
    (('m,'v) Framework_db.Versioned_model.snapshot,Framework_db.Error.t) result
  val versioned_force_delete : Recipient.change Recipient.grant -> ('m,'v) versioned -> tenant:int64 ->
    ('m,'v) Framework_db.Versioned_model.snapshot -> (unit,Framework_db.Error.t) result
  val versioned_change : Recipient.change Recipient.grant -> ('m,'v) versioned -> tenant:int64 ->
    ('m,'v) Framework_db.Versioned_model.change -> (('m,'v) Framework_db.Versioned_model.event,Framework_db.Error.t) result
end
