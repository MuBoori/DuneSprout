(** Authenticated keyset pagination. Provision a stable, independent
    dataset generation and purpose-branded keyring in application bootstrap. *)
type purpose
val purpose : purpose Framework_crypto.purpose
type service
type public
type tenant
type ('scope,'params,'row) reader
type error = Invalid_cursor | Invalid_configuration | Crypto_unavailable | Database of Framework_db.Error.t
type 'r page = private { items : 'r list; next : Framework_core.Cursor_token.t option }
type 'r window = private {
  items : 'r list;
  previous : Framework_core.Cursor_token.t option;
  next : Framework_core.Cursor_token.t option;
}

val create : runtime:Framework_crypto.runtime -> keys:purpose Framework_crypto.Encryption.keyring ->
  clock:_ Eio.Time.clock -> dataset:string -> ttl_seconds:int -> (service,error) result

val public : service -> pool:Framework_db.Postgres.pool -> route:Framework_core.Safe_url.t -> version:int ->
  ('p,'k,'r) Framework_db.Query.Keyset.t -> ((public,'p,'r) reader,error) result
val tenant : service -> binding:Framework_db.Postgres.Tenant.binding -> route:Framework_core.Safe_url.t ->
  version:int -> (int64 * 'p,'k,'r) Framework_db.Query.Keyset.t -> ((tenant,'p,'r) reader,error) result
val page : ('scope,'p,'r) reader -> 'p -> ?after:Framework_core.Cursor_token.t -> unit -> ('r page,error) result

(** Follow an authenticated Next or Previous link. Rows remain in the declared
    query order. Previous links require [navigate], while Next links also work
    with [page]. *)
val navigate : ('scope,'p,'r) reader -> 'p -> ?cursor:Framework_core.Cursor_token.t -> unit -> ('r window,error) result

(** Shared-login readers require a current account read grant on every page.
    [policy] identifies the reviewed repository policy in the cursor scope. *)
type ('p,'r) shared_reader
val shared : service -> binding:Account_service.Shared_tenant.binding -> route:Framework_core.Safe_url.t ->
  policy:string -> version:int -> (int64 * 'p,'k,'r) Framework_db.Query.Keyset.t ->
  (('p,'r) shared_reader,error) result
val shared_page : ('p,'r) shared_reader -> grant:Account_service.Recipient.read Account_service.Recipient.grant ->
  tenant:int64 -> 'p -> ?after:Framework_core.Cursor_token.t -> unit -> ('r page,error) result
val shared_navigate : ('p,'r) shared_reader -> grant:Account_service.Recipient.read Account_service.Recipient.grant ->
  tenant:int64 -> 'p -> ?cursor:Framework_core.Cursor_token.t -> unit -> ('r window,error) result
