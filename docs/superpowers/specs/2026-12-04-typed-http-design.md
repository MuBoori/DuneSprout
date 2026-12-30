# Typed HTTP routing and request isolation

Design for the next development milestone, 2026-12-04, under the [security contract](2026-12-03-ocaml-framework-security-contract.md) and [PQ amendment](2026-12-03-post-quantum-security.md). This slice advances portions of `routing-01`, `http-01` through `http-04`, and `agent-dev-01`. The prerequisite DB domain-admission and HTTP fatal-exception fixes passed [provider qualification and independent review](../../verification/crypto-provider-review-2026-12-04.md) at `4aa902d`; that milestone closed in `a1bf746`. The local typed HTTP implementation uses the interfaces and supported build checks below. Independent qualification and production ingress remain separate milestones.

## Public behavior and ownership

The default stack has one compiled router. Every handler receives only the selected endpoint's guard and validated input. A public GET receives `()` and `()`, including when a browser supplies cookies, a query, Authorization or a request body. Only reviewed builders define other access policies. No public request, raw form callback, service locator, pool, guard factory, dispatch entry, listener, response observer or credential delivery operation is available. Public documents retain escaped `View.render`. A future credential-bearing form cannot enter that document type.

`lib/http/http.{ml,mli}` implements `Framework_http.Http`. The package contains a separate reviewed `framework-http.internal` library for declarations, raw ingress, the matcher, scope, recipes and wire preparation. A restricted `framework-http.bootstrap` library binds the real Eio socket and sink. Dependency order is internal → core/view/Eio, HTTP facade → internal, bootstrap → facade/internal. Internal has no dependency on bootstrap, a database, crypto, accounts or Kit. Only Kit's root creates the runtime and owns shutdown. The ordinary demo library depends directly only on core/view/HTTP; reviewed code assembles the registry. Do not re-export the entire internal module from the facade, including under a Dune wrapping alias.

The following signatures fix the public API. The four identity-bearing types have manifest aliases in the actual `.mli` to the corresponding **abstract** owner declarations (`Contract.endpoint`, `Contract.route`, `Contract.t`, `Reply.t`). These owners must keep variants, existential constructors, record fields and projection of wire bytes out of their type equations, even when their CMIs are loaded to resolve equality. Other public types below are facade-owned. Facade functions explicitly forward values and copy bounded metadata on inspection. Retaining a public `response` gives no observer or generic rendering operation.

```ocaml
type ('guard,'input) endpoint
type route
type t
type response
type declaration_error = Invalid_declaration | Duplicate_declaration | Too_many_routes
type meth = Get | Head
type access = Public of string | Protected of string
type csrf = Safe_method
type manifest_entry = private {
  name : string; meth : meth; path : string; access : access; csrf : csrf;
}
val public_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit, unit) endpoint, declaration_error) result
val route : ('g,'i) endpoint -> ('g -> 'i -> response) -> route
val create : route list -> (t, declaration_error) result
val routes : t -> manifest_entry list
val text : ?status:int -> string -> response
val html : ?status:int -> Framework_view.View.document -> response
```

The root installs required `GET /private` under name `private` and policy `authentication-not-configured`. Its preparation always denies with 403. Ordinary application code declares `GET /` (`home`, reason `Framework demonstration`) and `GET /health` (`health`, reason `Explicit liveness endpoint`). Combine required and ordinary routes before compilation; any collision prevents startup. `/preview` is removed. Its well-framed POST requests return 404 even without cookies. No unsafe HTTP method is registrable in this slice. Public GET receives no write services from bootstrap. The type system cannot prove the absence of arbitrary effects in captured application closures. No sessions, CSRF implementation, account DB, credential delivery, production TLS or runtime AI integration ships here.

## Shared types and the reviewed path

These are the required operations among sibling units, not public entry points. Module names in this section are relative to `Framework_http_internal`. Type syntax with `_` stands for the appropriate polymorphic Eio resource row, as in the installed Eio interfaces. Each listed module has a separate `.mli`.

```ocaml
(* Declaration *)
type ('g,'i) t
type error = Invalid_declaration | Duplicate_declaration | Too_many_routes
type meth = Get | Head
type access = Public of string | Protected of string
type entry = private { name:string; meth:meth; path:string; access:access }
val public_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit,unit) t, error) result
val protected_read : meth:meth -> name:string -> path:Framework_core.Safe_url.t ->
  policy:string -> (('g,'i) t, error) result
val entry : ('g,'i) t -> entry

(* Ingress. Only the parser, matcher and reviewed adapter can use this type. *)
type t
val make : meth:string -> target:string -> headers:(string * string) list ->
  body:string -> peer:Eio.Net.Sockaddr.stream -> t
val meth : t -> string
val target : t -> string
val peer : t -> Eio.Net.Sockaddr.stream
val form : t -> ((string * string) list, string) result

(* Contract. The existential pairing stays in contract.ml. *)
type ('g,'i) endpoint
type route
type t
type denial = Forbidden | Invalid_input
val bind : ('g,'i) Declaration.t ->
  prepare:(Scope.t -> Ingress.t -> ('g * 'i, denial) result) -> ('g,'i) endpoint
val route : ('g,'i) endpoint -> ('g -> 'i -> Reply.t) -> route
val create : route list -> (t, Declaration.error) result
val entries : t -> Declaration.entry list
val handle : t -> Scope.t -> Ingress.t -> Reply.t
```

`Contract` alone owns registry lookup, 404/405 (including Allow), path validation, endpoint preparation and handler invocation. Pair `('g,'i) endpoint` with precisely `('g -> 'i -> Reply.t)` inside a private existential. An endpoint contains its validated static description and its runtime preparation closure. Public construction binds the checked GET to a fixed unit preparation. Named private endpoints use a reviewed local declaration and service-bound preparation with no public policy callbacks. `Forbidden` returns fixed 403 and `Invalid_input` fixed 422, without invoking the handler. The examples and CLI use one `Demo_routes.create : unit -> (Http.t, unit) result` assembling these values. A future adapter must be able to describe service-bound routes offline, using the same static declarations as execution and binding service operations only when serving. Do not construct dummy DB/provider services, start a pool to list routes, or design a public injection framework. Keep raw headers internal; the first credential reader will require a separate reviewed bounded duplicate-preserving API. `Ingress.form` retains current parser coverage but is unavailable to ordinary application callbacks.

## Ownership from accept through write

The socket callback allocates one commitment per connection and computes one expiry before reading the head. Reject a nonfinite, nonpositive or unrepresentable duration/expiry before it could grant a longer deadline. Convert seconds to a positive `Mtime.Span` with checked conversion; `Mtime.add_span` on `Eio.Time.Mono.now clock` must succeed. Schedule a cooperative timeout at that instant using `Eio.Time.Mono.sleep_until` racing the request in `Eio.Fiber.first`. Every synchronous authority check treats `now >= expiry` as `Eio.Time.Timeout`. Parsing never resets the budget. The checked types below provide a restricted testable boundary.

```ocaml
(* Scope. t is the capturable witness, not the mutable dispatch record. *)
type t
exception Invalid_scope
val with_request : clock:_ Eio.Time.Mono.t -> expires:Mtime.t -> (t -> 'a) -> 'a
val with_handler : t -> (unit -> 'a) -> 'a
val check_handling : t -> unit
val check_writing : t -> unit
val consume_bound : t -> unit
val fork_handler_daemon : t -> (unit -> [ `Stop_daemon ]) -> unit

(* Reply. The projection below is private to reviewed serializers and tests. *)
type t
type prepared
type wire = private { head : string; body : string }
type emergency = Bad_request | Incomplete | Too_large | Expectation_failed
               | Too_many_headers | Unsupported_version | Timeout | Internal_error
val text : ?status:int -> string -> t
val html : ?status:int -> Framework_view.View.document -> t
val method_not_allowed : Declaration.meth list -> t
val scope_response : Scope.t -> t -> t
val prepare : Scope.t -> head_only:bool -> t -> prepared
val wire : prepared -> wire
val authorize : Scope.t -> prepared -> unit
val emergency : head_only:bool -> emergency -> wire

(* Output. Each t belongs to exactly one accepted connection on its owner domain. *)
type t
exception Already_started
val create : write:(claim:(unit -> unit) -> Reply.wire -> unit) -> t
val started : t -> bool
val send : t -> authorize:(unit -> unit) -> Reply.wire -> unit

(* Dispatch, called while Scope.with_request is dynamically bound. *)
val dispatch_and_write : Contract.t -> Scope.t -> Ingress.t -> Output.t -> unit
```

1. `Scope.with_request` opens `Eio.Cancel.sub`, establishes a fresh private `Eio.Fiber.with_binding` identity and owns final closure. A witness contains an immutable `Domain.id` and a fresh private `unit ref` used only for physical identity. It has no pointer to ingress, mutable scope state, secrets or cancellation contexts. Resolve mutable state only from the current private binding. First reject the wrong domain using `Domain.self ()`, then missing binding, mismatched identity or disallowed phase. Only then consult the matching live context. At each sensitive use check `Eio.Cancel.check` on the originating outer request, `Eio.Fiber.check ()`, and the absolute monotonic expiry. In Handling also check `Eio.Switch.check` on the originating handler switch, including during cancellation-protected cleanup. Never consult either origin after its bracket ends.
2. Start in Reading. After framing, `with_handler` establishes Handling with a separate `Eio.Switch.run` for preparation/handler. Inside that switch's callback a `Fun.protect` finally revokes Handling and drops its handle before any switch join or protected release hook. Dispatcher-owned outstanding work may use only daemons on this inner switch; they cancel/drain after the callback, without deferring a successful return forever. A synchronous grant operation may run in an inheriting fiber of the same live request. Inheritance does not establish switch membership. Suspendable work on behalf of a handler must attach to the owned scope and recheck before any sensitive effect after a suspension. There is no public spawn/switch/scope API. Ordinary exceptions yield a fixed 500 before commitment; use the qualified fatal classifier at every recovery boundary. Catch ordinary handler/prepare exceptions inside the invoked handling operation only after the prerequisite fatal/cancellation classifier and an explicit pass-through of `Eio.Time.Timeout`. Cancellations propagate, timeout yields a fixed 408, and fatal errors reach the runner. Enter Writing only after successful handler-scope drain (including a normal denial). On outer failure, skip Writing. In outer cleanup mark Closed and sever references to active contexts and request data before leaving `Cancel.sub`, including for inherited external bindings.
3. Plain replies contain only caller-supplied text or an escaped public document. Validate statuses 200–599 as today. `scope_response` is a restricted operation to bind a **plain** response to its owner while Handling; reject attempts to rebind a bound reply. No secrets are staged in this slice. During Writing, `prepare` verifies a bound reply's ownership against the *current* scope before rendering, makes the complete head/body separation (including HEAD suppression) and yields an opaque prepared reply tied to the current witness. `authorize` checks Writing and identity again after the sink has opened, and consumes a bound reply at most once using a request-local consumed bit. An attempted use by B cannot consume A's reply. Future credential-bearing responses require a private request-owned delivery ticket, verified commit and restricted final rendering. Public responses never expose its classified contents.
4. `Output.send` supplies a one-shot `claim` to the trusted transport. `write` opens `Eio.Buf_write.with_flow` under the request binding, invokes `claim ()` immediately before the first enqueue, emits the prepared head/body, flushes, and waits for its buffer-copy fiber to join. In that non-yielding claim check the commitment, call `authorize`, and mark the output started. If either check fails, enqueue zero bytes. Render headers, encode status/lengths and check scope before releasing bytes to the buffer. Release to the buffer is the disclosure decision; partial socket output cannot be recalled. A pre-claim failure may consume the still-unused opportunity for a single fixed emergency reply after scope closure, carrying only the recognized HEAD state. Use the same Output and its claim path with a 200 ms emergency-write limit; bypass only the closed request's authority for that fixed public error. On any post-claim failure, close the connection without a second status, even when `Buf_write.with_flow` attempts to flush on callback failure. `Eio.Io` on disconnect does not generate a retry. Preserve the previously reviewed fatal-propagation tests and classification through `Net.run_server` including aggregated fatal causes. Never print raw request fields, exception payloads or wire replies.

## Ingress, startup and compatibility

`Framework_http_bootstrap.run : sw:Eio.Switch.t -> net:_ Eio.Net.t -> clock:_ Eio.Time.Mono.t -> ?port:int -> ?request_timeout:float -> ?max_body_bytes:int -> ?max_header_bytes:int -> ?max_connections:int -> ?on_listening:(int -> unit) -> Http.t -> (unit, start_error) result`, where `start_error = Production_listener_disabled | Invalid_environment | Invalid_limits`. The real runner reads `FRAMEWORK_ENV` before listen. Exact `development` and `test` allow numeric IPv4 loopback only. Unset or `production` denies with CLI exit 3; empty/unknown configuration or invalid limits gets exit 2. No `--force`, arbitrary host, proxy or TLS escape. Surface I/O failure generically. Main's serve command uses exactly one `Eio_main.run` and outer switch and supplies its existing network/monotonic capabilities. A test can start and cancel this same runner in an existing runtime. Compute the allowed authority after binding port zero; accept exactly `127.0.0.1:<actual-port>` or also `127.0.0.1` at port 80 after existing OWS trimming. Reject duplicate, missing or mismatched Host with 400. Keep the direct accepted peer private; ignore forwarded authority. `/routes` is not an HTTP route. `framework-demo routes` remains offline in all environments.

Retain HTTP/1.1, one request per connection, close, backlog 64, defaults of 128 connections, 15 s deadline, 16,384 header bytes and 65,536 decoded body bytes. Keep the existing request-line/header-count and byte limits, strict CRLF and version/token/header handling, CL/TE ambiguity and duplicate framing rejection, `Expect` 417, unsupported HTTP version 505, 16-hex-digit chunk size-line ceiling, bounded chunks, and rejection of extensions/trailers. Oversize head/body yield 431/413. Preserve `Request_head` and `Ingress.form` tests (64 fields, 65,536 bytes, duplicate preservation before validation, strict percent decoding and required URL-encoded media type). Match exact path, ignore query for these endpoints, preserve existing malformed-target 400, absent-path 404, known-path method 405 with registered Allow in deterministic order. No GET fallback for HEAD. All recognized HEAD responses suppress body and Content-Length, including 405 and emergency errors. Non-HEAD 204/304 omit Content-Length; non-HEAD 205 has length zero. Keep existing CSP, nosniff, DENY, no-referrer, no-store, content type, and status validation. Do not add arbitrary response-header values. Request limits are not a general limit on application response allocation or blocking CPU/native work.

## Declarations and local discovery

Accept at most 256 routes. Inspect at most the first 257 list cells, rejecting overflow (including a cyclic tail). Names and named policies match ASCII `[a-z][a-z0-9_.-]*`, 1–64 bytes. Public reason is printable ASCII 1–128 bytes, nonblank. Path is at most 256 bytes, `/` or slash-separated nonempty RFC unreserved ASCII segments excluding `.` and `..`. A `Safe_url.t` alone can include query/fragment and is insufficient for route declarations. Reject duplicate names or method/path pairs from either ordinary or mandatory routes. Prefer overflow detection before compilation; reject invalid declarations at construction and return fixed error codes without echoing submitted values. Registry metadata sorted bytewise by path then method then name, Allow sorted by method. `routes` output derives from this registry without invoking a handler or constructing a provider/database. Copy to facade-owned immutable records only on discovery. Serialize with Yojson and treat descriptions as inert public data.

Keep human `routes` output (one deterministic method/path/access line per route) and add `routes --json`. After parsing use the existing CLI v1 envelope, `operation` `routes`. Each `data.routes` entry has fixed keys `name`, `method`, `path`, `access` and `csrf`. `access` is either `{"kind":"public","reason":"…"}` or `{"kind":"protected","policy":"…"}`. `csrf` is `safe_method` for all declarations here. Invalid assembly returns exit 2, `invalid_route_registry`, fixed message `Invalid route registry`. Preserve Cmdliner's normal help/version/argument errors and existing migration/generator/repository envelopes. Example of one entry in isolation:

```json
{"name":"health","method":"GET","path":"/health","access":{"kind":"public","reason":"Explicit liveness endpoint"},"csrf":"safe_method"}
```

## Physical visibility and ordinary build membership

Set `(implicit_transitive_deps false)` in each supported consumer’s own `dune-project`. OCaml 5.5.2 and Dune 3.25 give the ordinary facade a direct `-I` and its internal representation owner a hidden `-H`. The initial smaller preflight rejected its owner fixtures. During the actual cutover, Dune’s `-no-alias-deps` allowed a module alias to resolve a member in a hidden owner. A passing Dune compilation under this setting alone cannot establish the physical boundary.

The gate separately invokes the selected compiler for every ordinary implementation and interface (including inventoried generated sources), using `-i -nocwd -alias-deps`, warnings 8/74 as errors, the approved self and facade visible directories, the internal CMI directory as hidden, and the verified wrapper open. Resolve the three public facade CMI sets and the hidden owner from their named Dune libraries. Workspace object directories must contain the same selected CMIs. Package-only builds use the exact installed directories. Verify the CMI unit names and directory membership in either case. Reconcile every self-directory CMI against the ordinary unit set and wrapper before invoking the compiler. Infer the signature without producing artifacts, executing application code or replaying CMT arguments. The generated wrapper retains its separately checked alias-only bootstrap shape. The build cost is one additional compiler invocation per ordinary source on a gate rebuild. No per-request code is involved. Applications using the installed packages must adopt an equivalent strict source check and graph/CMT policy. Qualify explicit references via actual dependency access as positive controls and hidden owner access through the strict pass as negative controls in each profile.


Use a fixed supported demo layout. Add a private `bin/demo_boundary_check.ml` executable using `compiler-libs.common`, `framework_policy`, Yojson and Digestif (already installed). It reads a narrow `config/demo-boundary.json` inventory with these fields: exact relative configuration paths and approved SHA-256 for `dune-project` and the demo root/controller stanzas; privileged root and demo_data implementation/interface source paths and their roles; individually approved external migration source paths and copied basenames; optional reviewed generated ordinary outputs; and the compiler's direct facade directories. Inventory documentation is `config/trusted-modules.md`. The root's approved stanza explicitly names every privileged module/library. The wrapped `demo_controllers` stanza uses standard module discovery and exactly the three public dependencies. Reject nested/extra Dune project or stanza files, unclassified ML sources, alternate preprocessing/foreign objects or new dependencies outside those approved stanzas. Compare SHA-256 of the approved stanza bytes rather than implementing a Dune evaluator. Any stanza formatting or dependency change requires updating the reviewed hash. Bind the supported top-level `dune-project` path/bytes to its reviewed strict configuration in the same inventory, and independently check actual recorded visibility. Include `dune-project` in the hashes to avoid trusting a textual substring in a comment. The checker, gate rule and parent build configuration are trusted repository code subject to review; a party replacing these controls can replace the policy.

Place the rule in `config/http-boundary/dune`, outside the application. It creates the per-profile target `demo-boundary.checked` via `with-stdout-to` on the checker, with two ordinary aliases `all` and `runtest` depending on that target. Inputs include the inventory, root project/Dune configuration, the named authored-file set `(:authored (source_tree ../../examples/demo))`, explicit demo and controllers `dune` dependencies, the ordinary wrapper `../../examples/demo/controllers/demo_controllers.ml-gen`, and named Dune dependency expansions for (1) `controllers/*.ml`, (2) `controllers/*.mli`, (3) root `examples/demo/*.ml` including file-specific copied migrations, and (4) `controllers/.demo_controllers.objs/byte/*.cmt`. Bind each with `glob_files` relative to the rule directory. Glob all ordinary byte CMIs and supply the exact direct/hidden interface directories needed by the existing policy resolver, using declared CMI glob dependencies in the same sandbox. The source-tree dependency covers authored files/Dune stanzas in subdirectories even when current stanzas ignore them. Use explicit paths/globs for generated build targets, not a scan of the source checkout alone. Invoke the checker as follows; angle-bracket groups mean the concrete Dune-expanded file lists, not shell globbing:

```text
demo_boundary_check --compiler <selected-ocamlc> --build-root ../.. --layout ../demo-boundary.json
  --core-cmis <selected core CMIs> --view-cmis <selected view CMIs>
  --http-cmis <selected facade CMIs> --owner-cmis <selected internal CMIs>
  --demo ../../examples/demo --project ../../dune-project
  --wrapper ../../examples/demo/controllers/demo_controllers.ml-gen
  --authored <source_tree paths> --ordinary-ml <ml paths> --ordinary-mli <mli paths>
  --root-ml <ml paths> --ordinary-cmt <cmt paths>
```

The checker exits 0 and prints only `ok` on successful reconciliation; otherwise it exits nonzero with the failing rule and safe relative unit/path on stderr. No shell discovery, nested Dune, `dune describe` inside actions or traversal of old build-profile directories. Compare projected source and artifact sets as well as individual members:

1. Compare the named Dune-authored file set (distinguished from added generated-target paths) to the supported flat controller directory and explicit trusted root/repository/migration inventory. Every ordinary `.mli` must have a matching `.ml`. Classify generated ordinary implementations by exact reviewed output/source-producing stanza; include each in the same checks. A new correctly named ordinary helper in the flat directory must be built and scanned without changing an allowlist. Reject an unclassified root helper even if its executable stanza ignores it. Treat Dune-created artifacts such as the generated executable `main.mli` distinctly from privileged authored implementation sources.
2. For each ordinary implementation basename `x.ml` require exactly one actual `demo_controllers__X.cmt` and the corresponding CMT unit `Demo_controllers__X` (OCaml module capitalization). Reject duplicate/missing/extra artifacts or unsupported module naming. Use `Cmt_format.read_cmt` to require complete Implementation annotations, the exact expected `cmt_modname`, normalized `cmt_sourcefile` resolved under this build context, and the compiler-recorded source digest matching the actual source bytes with the compiler's Digest algorithm. Call `Framework_policy.Policy.check_cmt ~build_root` on each such CMT. Independently compare its `cmt_loadpath.visible` against ordinary self, the three direct facades and the compiler standard-library path(s) for the supported switch. Permit the compiler's normal current-directory entry only after resolving it to the known compilation working directory; it must contain no privileged compilation units. Reject privileged or unclassified visible CMI directories. The qualified hidden path is allowed solely for transitive type resolution. Do not fail on inferred internal type equality or mere CMT import digests.
3. Treat precisely one `demo_controllers.cmt` as the Dune-generated public wrapper. Verify its unit/source/digest against `Demo_controllers` and the known `demo_controllers.ml-gen`. Inspect its implementation typed tree in this same checker: allow only the pinned wrapper shape of module alias bindings (and Dune's inert compiler/documentation attributes), with exactly one `X = Demo_controllers__X` resolving to the persistent matching expected module per ordinary implementation. No other value, include, application, item or alias target is a wrapper exception. Test these conditions against the actual pinned wrapper, including a generated-source identity mismatch. An additional user-authored wrapper or root `demo_controllers.ml` is rejected.
4. Preserve reviewed migration registration. Along with the existing file-specific `copy_files`, explicit `demo_data` module, compiled `App_migrations.manifest` and trust-inventory entry, add the reviewed source/destination to `config/demo-boundary.json` and update the approved root Dune-file SHA-256. The new destination belongs only to the inventoried compiled-migration role. No wildcard copy/exemption. Update and rerun the disposable registration recipe in `docs/postgresql.md`; the machine inventory additions are explicit steps, and merely generating an unregistered source does not grant it a role. A trusted stanza change outside migrations requires reviewing its authority and updating its inventory too.

The executable links only after the check, which also gates the documented `@all` and `@runtest` builds in each profile; downstream supported projects must adopt that gate and strict setting. Independently invoking a compiler or disabling the build policy is outside the guarantee. Its maintenance cost is a small machine inventory, reviewed hashes of the project and two stanza files, a CMT checker and a pinned Dune wrapper/layout fixture. No general Dune parser or whole-project attestation system is required.

## Supported build boundary and evidence

Separate the controller and trusted root physically and enforce the direct dependency/load-path boundary for ordinary units. Check every ordinary implementation CMT and every application-owned bridge in both profiles; cover generated application units as implemented, and fail for unclassified additions, missing CMTs or extra trusted-root modules. Review exact facade forwarding and public exports. `cmt_imports` can include internal type identities required for safe facade types and is not by itself a violation. For typed-tree checks inspect **explicit source-resolved** module/module-type, type/constructor/record label and value references (including annotations, patterns, aliases, opens/includes, first-class packaging, functor operands/results and wrapped `__` names). Preserve source-qualified safe facade references and check an ordinary alias's defining reference. For an application bridge with fresh declaration UIDs, the bridge's own build membership and scan supply evidence. Do not reject harmless inferred types merely because equality resolves to an internal owner. Tests include public annotations, safe local module aliases, manifest-field matching and independent reviewed-provider/ordinary-handler/runner composition. Physical inability to name internals in an ordinary build and policy rejection of explicit references compiled with reviewed test visibility are separate checks. An explicit raw source use with unresolved privileged provenance fails closed in the supported surface. This is bounded defense for the supported graph. Generic effect/dataflow proofs, unreviewed linked code, native code and replaced tooling are outside these guarantees.

The implementation plan (historical material omitted) separates prerequisites against the old router, private state/response primitives, and a single atomic cutover. It requires behavior-changing security regressions before fixes, controlled concurrent/cancellation tests, real loopback framing/deadline/output tests, CMI/policy negatives with positive controls and the complete isolated PostgreSQL/crypto suites in both profiles. Preserve warnings 8/74 and database TCP denial. No measure in this milestone qualifies production ingress or RSA support.
