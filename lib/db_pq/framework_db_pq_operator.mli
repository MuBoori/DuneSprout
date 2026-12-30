(** Reviewed operator authority. Provisioning and the socket directory belong to
    the trusted deployment account. Create the operator inside Eio. Fibers on its originating scheduler thread
    may share it. Foreign threads cannot use the connector or change its generations. *)
type operator
type connector
type generation
type shutdown = Clean | Failed
type error = Invalid | Busy | Superseded | Unavailable | Cleanup_failed

val generation : sequence:int64 -> bundle:string -> sha384:string -> (generation, error) result
val with_operator : Eio_unix.Stdenv.base -> helper:string -> socket_parent:string ->
  role:string -> database:string -> revoked_through:int64 ->
  (operator -> connector -> 'a) -> ('a * shutdown, error) result
(** The supplied helper must match the binary built with this library. The
    inclusive revocation floor must come from persistent deployment policy. *)

val activate : operator -> generation -> (unit, error) result
(** Warms the candidate before redirecting admissions. Admitted work on the old
    pool has up to five seconds to complete. A failed warmup keeps the current pool. *)

val revoke : operator -> through:int64 -> (unit, error) result
(** Advance the inclusive process-local floor and synchronously retire all affected
    helpers and pools. Independent server-side PKI withdrawal is the operator's duty. *)

val use : connector ->
  (Framework_db.Postgres.runtime Framework_db.Postgres.session -> ('a, Framework_db.Error.t) result) ->
  ('a, Framework_db.Error.t) result

val read_router : primary:connector -> standby:connector ->
  (Framework_db.Postgres.Read_router.t, error) result
(** Combine distinct reader roles for the same database on this Eio domain.
    The deployment establishes the physical replication relationship and grants.
    Each read admits only the selected connector's active generation. *)

module Wal_receiver : sig
  (** Offline, operator-owned policy for a single physical WAL source.
      Construction reads local directory metadata. No function opens a
      connection, launches a receiver or changes PostgreSQL state. *)
  type cluster_id
  type timeline
  type identity
  type primary
  type receiver
  type reconnect
  type t
  type attempt

  type rejection =
    | Invalid_identity | Invalid_role | Role_conflict | Generation_conflict
    | Revoked_generation | Invalid_receiver | Invalid_reconnect

  val cluster_id : string -> (cluster_id, rejection) result
  (** Canonical, positive unsigned 64-bit decimal PostgreSQL system identifier. *)

  val timeline : int64 -> (timeline, rejection) result
  (** Positive unsigned 32-bit PostgreSQL timeline number. *)

  val identity : cluster:cluster_id -> timeline:timeline -> identity

  val approve_primary : sql_role:string -> sql_generation:generation ->
    physical_role:string -> generation:generation -> revoked_through:int64 ->
    (primary, rejection) result
  (** The generation pins one reviewed bundle. Its path and digest must differ
      from the active SQL generation, and its sequence must exceed the persisted
      revocation floor. Live authentication must check the actual bundle,
      endpoint, peer and physical role. *)

  val private_receiver : directory:string -> (receiver, rejection) result
  (** Capture an existing owner-only directory identity for the fixed
      PostgreSQL Unix socket name. The policy exposes no socket address. *)

  val same_directory : receiver -> receiver -> bool
  (** Compare captured filesystem identities, including aliases of one directory. *)

  val directory_current : receiver -> bool
  (** Check that the captured path still names the same private directory. *)

  val reconnect : retries:int -> initial_ms:int -> maximum_ms:int ->
    (reconnect, rejection) result
  (** Allow 0 to 8 retries with exponential delays. The initial delay must
      be at least 100 ms and the maximum at most 30,000 ms. *)

  val make : primary:primary -> pin:identity -> receiver:receiver -> reconnect:reconnect -> t

  type failure = Transport_lost | Peer_refused | Protocol_refused
    | Cluster_mismatch | Timeline_mismatch | Generation_refused | Receiver_refused
    | Wal_removed | Unknown

  val check_primary : t -> physical_role:string -> generation:generation ->
    revoked_through:int64 -> (unit, failure) result
  (** Check the selected role and exact generation against the approval and
      current persisted revocation floor. The approved primary remembers its highest
      observed floor across checks and refuses a rollback. A new approval requires
      an independently restored durable floor. Live authentication remains separate. *)

  val check_receiver : t -> directory:string -> (unit, failure) result
  (** Recheck the private directory and its device/inode. The future connection
      owner still needs descriptor and kernel peer checks at use. *)

  val check_identity : t -> identity -> (unit, failure) result
  (** Compare the identity from the authenticated physical connection before
      entering CopyBoth. The policy treats either mismatch as terminal. *)

  module Floor_store : sig
    (** Durable floor access using a separately provisioned owner-only Unix
        socket database and least-privilege login. The caller controls the
        target and grants. No operation provisions rows or credentials. *)
    type authority_error =
      | Invalid | Unavailable | Missing | Commit_unknown | Policy_refused of rejection
    type key
    type reader
    type writer
    type approval

    val key : pin:identity -> physical_role:string -> endpoint_key:string ->
      (key, authority_error) result
    (** The stable operator-provisioned endpoint key identifies the same
        approved binding across credential rotations. It is not a DNS lookup. *)

    val reader : login:string -> uri:string -> (reader, authority_error) result
    val writer : login:string -> uri:string -> (writer, authority_error) result
    (** Bind the expected login to a private PostgreSQL configuration.
        Provision the writer separately from the receiver and ordinary apps. *)

    val read : stdenv:Caqti_eio.stdenv -> reader -> key -> (int64, authority_error) result
    val raise_to : stdenv:Caqti_eio.stdenv -> writer -> key -> requested:int64 ->
      (int64, authority_error) result
    (** Raise the inclusive floor in a transaction and return the observed
        floor. The provisioned writer name and role OID must match even
        when the floor already meets the request. After [Commit_unknown]
        read through a fresh authorized reader. A floor at or above the
        request confirms the state. *)

    val approve : stdenv:Caqti_eio.stdenv -> reader -> key -> sql_role:string ->
      sql_generation:generation -> generation:generation -> receiver:receiver ->
      reconnect:reconnect -> (approval, authority_error) result
    (** Open a policy for exactly the stored physical binding. Live bundle
        authentication and fresh physical identity verification remain separate. *)

    val policy : approval -> t
    val check_current : stdenv:Caqti_eio.stdenv -> approval -> (unit, authority_error) result
    (** Re-read the same binding before admission of each fresh attempt.
        A successful observation is not a lease over a later revocation. *)
  end

  type stop = Reconnect_exhausted | Peer_authentication_failed | Protocol_rejected
    | Cluster_refused | Timeline_refused | Primary_policy_refused
    | Receiver_policy_refused | Fresh_base_backup_required | Inspect_current_state
  type decision = Retry of { delay_ms : int; attempt : attempt } | Stop of stop

  val start : t -> attempt
  (** Start a fresh operator-approved retry budget. The future supervisor
      owns this state and must carry it across reconnect attempts. *)

  val after_clean_disconnect : attempt -> decision
  (** Consume the same finite budget after a proven clean disconnect by
      the approved local receiver. Abrupt or ambiguous ends are failures. *)

  val after_failure : attempt -> failure -> decision
  (** Only a classified transport loss permits an automatic retry. Terminal
      decisions perform no reseed, promotion or failover. *)
end

module Private_pair : sig
  (** Offline enrollment for a directly routed private IPv4 pair. The constructor
      seals operator declarations. It grants no network authority. *)
  type declaration = {
    primary_host : string;
    standby_host : string;
    primary_address : string;
    standby_address : string;
    port : int;
    system_identifier : string;
    timeline : int64;
    server_dns : string;
    physical_role : string;
    client_cn : string;
    server_ca_spki : string;
    sql_client_ca_spki : string;
    wal_client_ca_spki : string;
    authority : string;
    floor_reader : string;
    endpoint_key : string;
    evidence : string;
  }
  type t
  type error =
    | Invalid_endpoint | Invalid_identity | Invalid_credential | Invalid_authority
    | Invalid_evidence | Approval_mismatch | Authority_reuse

  val fingerprint : declaration -> (string, error) result
  (** Lowercase SHA-384 fingerprint of the canonical v1 declaration. Host
      inventory IDs are 32 lowercase hex digits. SPKI pins and the independently
      retained evidence fingerprint have 96 lowercase hex digits. *)

  val approve : expected:string -> declaration -> (t, error) result
  (** [expected] comes from independent operator approval. This verifies
      correspondence to that pin. The caller establishes its provenance. *)

  val declaration : t -> declaration
  val primary_socket : t -> address:string -> port:int -> bool
  val standby_address : t -> address:string -> bool
  (** A standby source address has an ephemeral TCP port. *)

  val same_enrollment : t -> t -> bool
  val check_binding : previous:t -> t -> (unit, error) result
  (** Refuse a different declaration reusing the same authority and endpoint
      key. The caller supplies the previous approved binding. This function
      performs no persistence, synchronization, or provisioning. *)


  module Server_guard : sig
    type staged = private {snapshot : string; sha384 : string; enrollment_sha384 : string}

    val project : t -> sql_role:string -> database:string -> client_cn:string ->
      (staged, error) result
    (** Produce bounded startup staging inputs from an approved enrollment.
        The installed guard validates them before refusing private listening. *)
  end

  module Binding_store : sig
    (** Explicit private PostgreSQL authority. Apply the separately installed
        provisioning schema and grant distinct dedicated logins first. *)
    type reader
    type provisioner
    type status = Inserted | Already_bound
    type failure = Invalid | Forbidden | Missing | Conflict | Unavailable | Commit_unknown

    val reader : login:string -> uri:string -> (reader, failure) result
    val provisioner : login:string -> uri:string -> (provisioner, failure) result

    val establish : stdenv:Caqti_eio.stdenv -> provisioner -> t ->
      (status, failure) result
    (** Atomically bind the authority and endpoint key. [Conflict] means the
        key is occupied and the provisioner cannot confirm the same binding.
        A rejected insert, including a missing reader, yields [Unavailable].
        After [Commit_unknown],
        use a fresh authorized reader observation. Never retry automatically. *)

    val verify : stdenv:Caqti_eio.stdenv -> reader -> t -> (unit, failure) result
    (** [Forbidden] indicates a credential name inconsistent with the
        enrollment. [Missing] means no visible binding for that principal. *)
  end

  module Receiver_admission : sig
    type policy
    type attempt
    type failure =
      | Invalid | Forbidden | Binding_missing | Binding_mismatch | Floor_missing | Revoked
      | Unavailable | Expired | Consumed | Identity_mismatch

    val prepare : reader:Binding_store.reader -> enrollment:t -> generation:generation ->
      attempt_ms:int -> (policy, failure) result
    (** Bind one socket-only authority reader, enrollment and generation.
        The timeout is 100 through 5,000 ms. Keep the same policy across
        attempts to retain the observed floor high-water. *)

    val staging_descriptor : policy -> reader:Binding_store.reader -> generation:generation ->
      identity:Wal_receiver.identity -> physical_role:string -> endpoint_key:string ->
      (string, failure) result
    (** Produce the fixed inherited-descriptor bytes for the installed relay's
        non-dialing staging mode. Reject conflicting bootstrap configuration. *)

    val attempt_limit_ms : policy -> int
    val check_current : env:Eio_unix.Stdenv.base -> policy -> (unit, failure) result
    (** Read the same combined authority for an admitted stream. *)

    val before_connect : env:Eio_unix.Stdenv.base -> policy -> (attempt, failure) result
    (** Observe enrollment and floor in one fresh primary snapshot. The
        attempt deadline includes the time spent in this read. *)

    val after_identity : attempt -> observed:Wal_receiver.identity -> (unit, failure) result
    (** Consume the one-shot attempt and require the expected physical identity
        and another fresh authority snapshot before the deadline. The trusted
        caller supplies the identity from the same authenticated connection.
        Neither check opens that connection, reads a bundle, or grants a
        credential. A successful read does not lease the authority state. *)
  end
end


module Standby_reader : sig
  (** Reviewed private application standby admission. Unlike a general
      operator connector, the installed reader provides typed read operations.
      Each checked-out session must attest the approved PostgreSQL system
      identifier through the v5 guard before a business query. *)
  type declaration = {
    standby_host : string; app_host : string;
    standby_address : string; app_address : string; port : int;
    system_identifier : string; server_dns : string; server_ca_spki : string;
    reader_role : string; database : string; reader_cn : string; reader_ca_spki : string;
    evidence : string;
  }
  type approval
  type staged = private {snapshot : string; sha384 : string; enrollment_sha384 : string}
  type t

  val fingerprint : declaration -> (string, error) result
  val approve : expected:string -> declaration -> (approval, error) result
  val stage_server : approval -> staged

  module Floor_store : sig
    (** Separate primary PostgreSQL authority for v5 reader generations.
        Apply the installed schema and provision distinct floor principals and
        approved enrollment rows before opening a reader. *)
    type authority_error = Invalid | Unavailable | Missing | Commit_unknown
    type authority
    type reader
    type writer

    (** Independently pin the authority cluster and database. These identify
        the floor database, which is separate from the v5 standby profile. *)
    val authority : system_identifier:string -> database_oid:int64 -> (authority, authority_error) result

    (** Capture the configured private socket directory and expected login. *)
    val reader : authority:authority -> login:string -> uri:string -> (reader, authority_error) result
    val writer : authority:authority -> login:string -> uri:string -> (writer, authority_error) result

    val read : stdenv:Caqti_eio.stdenv -> reader -> profile:approval -> (int64, authority_error) result

    (** Advance the inclusive floor for the exact enrollment. After
        [Commit_unknown], read through a separate authorized reader. An
        observation at or above the request confirms the retained state. *)
    val raise_to : stdenv:Caqti_eio.stdenv -> writer -> profile:approval ->
      requested:int64 -> (int64, authority_error) result
  end

  val with_reader : Eio_unix.Stdenv.base -> helper:string -> socket_parent:string ->
    profile:approval -> revoked_through:int64 -> (t -> 'a) -> ('a * shutdown, error) result

  (** Load a durable floor before handing out a scoped reader. Recheck it
      during activation and around standby dispatch. Loss of authority or
      a decreasing floor invalidates the entire scope. At most four floor
      observations may be running or waiting for this reader. *)
  val with_retained_reader : Eio_unix.Stdenv.base -> helper:string -> socket_parent:string ->
    profile:approval -> floor_reader:Floor_store.reader -> (t -> 'a) -> ('a * shutdown, error) result

  val activate : t -> generation -> (unit, error) result

  (** The immediate in-process cutoff remains local to this scope. Advance
      the durable floor separately using [Floor_store.raise_to]. *)
  val revoke : t -> through:int64 -> (unit, error) result

  val find_opt : t -> ('p, 'r, [`Zero | `One]) Framework_db.Query.Read.t ->
    'p -> ('r option, Framework_db.Error.t) result
  val collect : t -> ('p, 'r, [`Zero | `One | `Many]) Framework_db.Query.Read.t ->
    'p -> ('r list, Framework_db.Error.t) result

  (** Bind the enrolled standby login to a reviewed tenant repository layout.
      The independent role OID is checked by each repository lookup. *)
  val bind_tenant : t -> login_oid:int64 -> tenant_id:int64 -> Framework_db.Schema.Tenant_v1.t ->
    (Framework_db.Postgres.Tenant_standby.reader, Framework_db.Error.t) result

  val read_router : primary:Framework_db.Postgres.pool -> standby:t ->
    (Framework_db.Postgres.Read_router.t, error) result
  (** The trusted composition may explicitly supply its local primary pool.
      The enclosed standby source still exposes only recovery-checked reads. *)
end
