# Classified Browser Response Delivery Design

2026-12-04. This design adds private browser response delivery through the existing HTTP owner, after the bounded policy correction identified by final storage review. The four delivery sections are implemented by plan Tasks 2–5; plan Task 1 resolves that prerequisite. Existing HTTP interfaces are unchanged at `41f012e`. See the [HTTP qualification](../../verification/typed-http-2026-12-04.md), [storage qualification and residual](../../verification/account-storage-2026-12-04.md), and implementation plan (historical material omitted). The user authorized continuous development, so the recorded engineering choices proceed without routine confirmation.

## Scope and approaches

Keep `View` and `Http.{html,text,route}` compatible, including ordinary HEAD, errors, metadata and query-bearing GETs. Keep the demo and offline discovery on the existing registry without account routes or crypto initialization. HTTP retains only its existing core/view/Eio/Mtime/Cohttp dependencies. Production listening and database TCP stay closed under the default PQ/no-RSA requirement.

Use a permanent restricted HTTP vocabulary, request protocol and bracket, plus separately compiled, uninstalled synthetic account contract/bridge/root for qualification. Bringing forward permanent token brands or commit receipts now would fix account namespaces and package obligations before there is a real issuer. Adding headers to `Http.response`, serializing classified data via `View`, or publicly exposing an exporter would give ordinary code the wrong sinks. A second matcher or registry would give discovery and serving independent route identities.

The following names and numeric selections are fixed for this milestone. Fixed safety limits apply to classified output only. The fixture deliberately exercises one private read, one credential form, one projected edit form, and redirects. The eventual registration, logout, note list/create/delete and recovery templates still need their reviewed closed constructors and account integration.

## Corrective prerequisite before delivery

The final storage review at 41f012e identified a policy false rejection: the ordinary alias and destructive substitution of the exact permitted `Framework_db.Postgres.Unit_of_work` both compile, but only the substitution is rejected because the new visitor checks its broader parent. Preserve the existing exact service allowance while retaining restricted full/normalized module-target checks and all other qualifier rules. Add paired inert positive controls and restricted-parent/executor controls, qualify both checker profiles and supported links, and independently review this bounded correction before delivery implementation. This changes no controller visibility, public API, dependency or authority. The implementation plan gives it a separate prerequisite task; the four delivery sections below retain their own numbering.

## Task 1. Implement the restricted output vocabulary

Use `Framework_http_internal.Reply.Browser_output` (`B` below). Keeping its implementation visible inside `Reply` and sealing the nested module at `reply.mli` gives the writer its serializer without exporting a second byte observer. A separate source unit for internal implementation is acceptable if its CMI/installed boundary is inventoried. The ordinary facade exports none of these names.

```ocaml
module Browser_output : sig
  type profile = Loopback | Protected
  type layout
  type projection
  type login_action
  type edit_action
  type clean_target
  type read_document
  type form_document
  type session_value
  type csrf_value
  type pair
  type t
  type form_result = Ready | Validation_failed | Revision_conflict
  val layout : title:string -> introduction:string -> layout option
  val projection : string -> projection option
  val login_action : Declaration.browser_destination -> login_action option
  val edit_action : Declaration.browser_destination -> edit_action option
  val clean_target : Declaration.browser_destination -> clean_target option
  val private_detail : layout -> projection -> read_document
  val login_form : layout -> login_action -> form_document
  val edit_form : layout -> edit_action -> projection -> form_document
  val session_value : string -> session_value option
  val csrf_value : string -> csrf_value option
  val pair : session_value -> csrf_value -> pair
  val private_read : read_document -> t
  val clean_form : form_result -> form_document -> csrf_value -> t
  val new_session_form : form_document -> pair -> t
  val clean_redirect : clean_target -> t
  val issued_redirect : clean_target -> pair -> t
  val cleared_redirect : clean_target -> t
end
```

**Named fixture targets.** Existing `Declaration.entry` has `{name; meth; path; access}` and only `Get | Head`. It cannot certify a POST action. Add the following restricted companion in `Declaration.mli`. It defines a statically designated destination *value*, without registering or dispatching a route.

```ocaml
type browser_role = Login_post | Edit_post | Redirect_get
type browser_destination
val browser_destination : role:browser_role -> name:string -> path:Framework_core.Safe_url.t ->
  (browser_destination, error) result
val browser_role : browser_destination -> browser_role
val browser_path : browser_destination -> string
```

Only the inventoried route declaration assembly (synthetic fixture today) calls the constructor with fixed names, roles and paths. The set of immutable `Redirect_get` constants it exports internally is the fixed redirect allowlist. The adapter receives *only* selected opaque `clean_target`/action values, never a runtime destination factory. The three B constructors recheck exact role and canonical path; the serializer accepts no strings or general URLs as targets. Reuse `Declaration.identifier/valid_path`, including its 256-byte ceiling. No query, fragment, dot segment, backslash, alternate authority, percent encoding or return-to. Verify by call-site inventory that no real route assembly instantiates these descriptors in this increment; include negative fixtures for role mismatch, invalid syntax and an ordinary dynamic target factory. Trusted components are part of the supported-build boundary.

No second router, name lookup, path matcher, production table or fake POST route. The future account declarations must own/reuse these exact named destinations and validate unique names, method/action identity, redirect membership and canonical bound IDs against the real registry before serving. Only static fixture paths work here. `Login_post/Edit_post` describe outgoing form method/role, and an inbound fixture POST to the same path as a registered fixture GET gets 405; an absent path remains 404. An alternative is a larger declaration change introducing renderable and dispatchable POST destinations together. Use the bounded descriptor now and require registry reconciliation at actual account integration. The fresh builder check accepted this separation under the literal call-site inventory and exact outgoing destination assertions. This does not waive real-registry reconciliation in the account milestone.

**Wire and admission limits.** Use at most 160 UTF-8 bytes of title, 512 of introduction, and 65,536 of single projection (fixture output bound, independent of a later note schema). Validate byte length before traversing, reject malformed UTF-8, NUL and disallowed controls. Permit LF/tab in projection, reject other C0 and DEL; use single-line copy for title/intro. Apply checked arithmetic to exact escaped output and a 262,144-byte maximum for the entire classified HTTP response including head, delimiters and body. Check before unbounded expansion/allocation. For title/intro reject all C0 and DEL. Exercise boundary units, multibyte inputs and a legal raw projection whose escaped result exceeds the cap. A future list must also bound its row count/bytes before materialization. Keep secret strings out of exception messages.

`session_value`/`csrf_value` check exactly 43 unpadded base64url characters encoding 32 bytes, including zero unused terminal bits. No accessors. `pair` contains exactly the supplied session and CSRF roles. Private detail emits escaped projection only in text. Each form contains exactly one POST to its typed action and one hidden `_token`; login owns `email` and password controls with no supplied values, edit owns an escaped `body` textarea. Keep status/labels/validation messages fixed; never echo submitted input. No form inside a read document, raw HTML, arbitrary controls, dynamic scripts, external assets, generalized headers or URLs. Escaping covers quote, ampersand, angle brackets and textarea termination. New-session form takes its hidden field and companion cookie from the same pair.

Protected names `__Host-fw-session` and `__Host-fw-csrf` carry `Secure; HttpOnly; Path=/; SameSite=Lax` without Domain. Loopback uses `fw-dev-session` and `fw-dev-csrf`, HttpOnly, Path=/, SameSite=Lax and no Secure. Issue exactly two independent Set-Cookie fields. Clear both using the exact profile and `Max-Age=0` with empty values. No refresh on ordinary read, HEAD or unchanged form. Private detail is 200. Clean forms use 200/422/409, new session form 200. Redirects use 303 with empty body and checked Location. Retain current no-store/nosniff/DENY/CSP defaults including form-action 'self'. Only clean form documents use same-origin referrer policy. Everything else uses no-referrer. Protected here means a serialization profile exercised under test.

Task 1 gates: table-test closed outputs with inert canaries via an uninstalled serializer harness or the private writer under test. Keep any direct testing access out of installed CMIs; use same-unit test compilation if needed. Positive controls include normal `Http.html`/`View.render`. Compile negatives mix value, document and target roles and attempt owner/alias access. Exercise exact cookie attributes, contexts, limits, escaping, hidden-field equality, error/redirect bytes and role/redirect-eligibility failure. No classified production entry point required in this increment.

## Task 2. Reserve, prepare, authorize and release once

Keep existing `Reply.prepare/wire/authorize`, `scope_response` for plain replies, `Output.send`, and `Scope.with_request/with_handler/check_handling/check_writing/consume_bound` signatures. Extend the restricted `Reply` interface as follows. Only reviewed bootstrap/matcher and their private fixtures use the two brackets. In the credential pipeline, only the inventoried transition bridge may call `after_confirmed_*` (the receipt-bound fixture bridge in this milestone). Task 4 documents the separate, uninstalled `Browser_writer_fixture` exception for literal protocol fault injection.

```ocaml
type terminal_denial = Denied | Missing | Conflict | Invalid_input | Unavailable
type browser_failure = Delivery_unavailable
type reservation
type plan
type browser_renderer = unit -> (Browser_output.t, browser_failure) result
val with_browser_request : profile:Browser_output.profile -> clock:_ Eio.Time.Mono.t ->
  expires:Mtime.t -> (Scope.t -> 'a) -> 'a
val with_browser_entry : Scope.t -> (unit -> t) -> t
val check_browser_entry : Scope.t -> unit
val unchanged_cookies : reservation -> browser_renderer -> plan
val after_confirmed_issue : reservation -> browser_renderer -> plan
val after_confirmed_clear : reservation -> browser_renderer -> plan
val stage_browser : Scope.t -> (reservation -> (plan, terminal_denial) result) ->
  (t, terminal_denial) result
```

Bootstrap replaces its single `Scope.with_request` call with `Reply.with_browser_request` using the same clock and unchanged accept-time expiry. This wrapper calls `Scope.with_request` exactly once. Lexically inside that fresh-witness callback it installs one empty Reply-owned Eio slot, calls the bootstrap continuation to parse/dispatch/write/flush, then marks the shared slot closed and clears all renderer/service references, candidate handles, receipts and prepared references in finally. The return from that cleanup into existing Scope closure has no yield. Fibers that inherited the binding observe a closed, cleared slot and its closed scope thereafter. No API installs a slot for a supplied witness. Loopback bootstrap fixes `Loopback`; Protected belongs only to synthetic dispatch pending future ingress qualification. No profile derives from request fields, endpoint callbacks or cookie contents. Reinstalling on the same witness is structurally unavailable, including to inherited fibers. A nested wrapper invocation allocates a genuinely different scope and restores the outer bindings on exit. Installation requires no Reading-phase lookup or new `Scope` API and permits no service resolution/render operation. Test this with actual nested live requests, ordinary no-installer compilation and stale/foreign scope rejection. Plain direct writer fixtures without a slot retain their existing semantics; classified operations without a matching slot fail closed.

The entry bracket requires current Handling and this request's slot. Its spent bit survives exit. It also installs a fresh private dynamic entry binding identifying this request and entry. `check_browser_entry` requires current Handling, the matching slot, that exact inherited dynamic binding and the still-active entry; stage and continuation admission both call it before sensitive work and after resumption. The entering fiber and descendants that inherit this binding are admitted while the bracket is open. A sibling forked before entry has the same request witness but no matching entry binding, so it cannot consume the first reservation or run the prepare continuation. The binding carries no public authority handle. Closing the bracket revokes the shared entry before teardown; inherited descendants then fail closed. Set it before invoking the callback, mark the active bracket closed in finally; stage may enter only inside this admitted bracket. The slot owns pending data across Writing; an escaped public classified `Reply.t` holds only an immutable `Scope.t` witness and fresh inert selector. It contains no projection, row ID, layout, credential, service, thunk, receipt, mutable authority pointer or reference back to the slot. Binding an already classified recipe through `scope_response` fails. Public plain content remains caller-owned.

Handling state goes Empty → Reserved(attempt) before invoking the callback, across yields, then either Staged(attempt, selector, effect, renderer) or Terminal_denial(reason). A second or stale entry/reservation/stage fails with `Scope.Invalid_scope` before its callback; it cannot overwrite an existing owner result. Validate owner domain, current physical scope/attempt and phase before mutable access, and again on resumption. A plan for the wrong reservation cannot seal. A live admitted callback failure that may have had effects, mismatched plan or failure to seal records Unavailable before control can return to ordinary code. Known `Error e` from an admitted operation irreversibly records its exact trusted denial. Drop all candidate data. A live unchanged-cookie 422/409 form is an `Ok` plan of the original operation, never a second attempt. Never reopen or repeat a mutation. Propagate fatal/cancel/expiry through existing HTTP handling.

In Writing perform one selection for this slot. Check current Writing/deadline first; select trusted Terminal_denial before touching *any* alternate plain, bound or foreign recipe. Fixed mappings are 403/404/409/422/503 respectively, fixed public text, no cookie, no-store/no-referrer and existing recognized HEAD suppression. An admitted operation left Reserved on Handling exit fails closed as Unavailable. Choosing plain after successful staging discards the plan (effects could already have committed). A classified ticket must match owner, selector, eligible staged effect and attempt. Reject unexpected classified HEAD before render/export; select fixed bodyless 503 for a live internal delivery mismatch. Pre-entry foreign/stale probes must not alter the owner's slot. A second prepare/claim of a consumed candidate fails.

Transition Staged → Preparing without a yield *before* invoking the sole vetted renderer. The bridge has already constructed the plan from the exact receipt; compare inert attempt/effect identities. Renderer and scoped export wrappers check Writing before work, after every suspension before sensitive use and just before returning. After return the writer checks Writing, selected attempt, output's closed effect (unchanged/issue/clear), and bounded serialization before producing a fresh prepared identity. Any live expected failure, including partial export/overflow, discards every classified byte and selects fixed 503; it cannot retry. Fatal/cancel/expiry propagate. The safely prepared public denial/failure also has one selection identity. Keep the scope/attempt/effect/prepared identity in the slot through claim; release renderer/payload as soon as no longer needed.

`Dispatch.dispatch_and_write` passes the same prepared value to `Reply.wire` and `Reply.authorize`. The trusted sink opens before claim. `authorize` checks live Writing, owner, exact selected prepared identity and approved effect, then consumes scope-bound output. `Output` marks started immediately before enqueue with no yield between checks, consume, commit and first enqueue. No callbacks, database or crypto during those checks. Clear protected values/receipts on failure, abandonment, claim, cancellation and slot closure via finally; bytes may live in trusted enqueue buffers or the managed heap. Before claim only the established fixed emergency path may recover from exceptions; after claim close without a second status. A completed commit or enqueue does not guarantee delivery.

For this increment only, an uninstalled reviewed provider enters the entry bracket around its synthetic operation and ordinary response selector using an existing static GET. Task 3 replaces that fixture arrangement with the genuine matcher bracket; no private production route is introduced to enable Task 2 tests.

Task 2 gates: deterministic `test_http_scope`, `test_http_output` with Eio mock clocks, barrier-controlled suspend/resume and real dispatch/sink. Force a pre-entry sibling to try reservation and saved continuation while the rightful owner is paused before first stage, assert zero effects and then owner success; permit an inherited child while the entry remains active and reject it after closure. Also force competing stage, Staged → Preparing reentry, wrong reservation/effect/prepared identity, wrong domain/live B then successful owner A, stale ticket, protected cancellation, equality at expiry, sink opening and post-enqueue failure. Check counter deltas, no partial issue fields, one status at most and a healthy next request. Stage failure in an uninstalled provider then have an ordinary handler ignore Missing/Unavailable and return plain 200; require exact 404/503 via the writer, no sentinel/cookie/render/export/retry. Cover all five mappings, alternate foreign ticket, authorized synthetic unchanged-cookie 422/409, and recognized HEAD.

## Task 3. Bind one clean browser entry around preparation and handler

```ocaml
(* Contract.mli, in addition to existing bind *)
val bind_browser : ('g,'i) Declaration.t ->
  with_frame:(Scope.t -> (unit -> Reply.t) -> Reply.t) ->
  prepare:(Scope.t -> Ingress.t -> ('g * 'i, denial) result) -> ('g,'i) endpoint
```

For these static browser-bound fixture routes, require exact byte equality of `Ingress.target` and the matched declaration's canonical path, and an explicit GET declaration. This conservatively applies the clean check to *all new browser-bound routes* in this increment. Reject a query, including trailing `?`, before frame entry, prepare, session allocation or projection, with generic 400/no-referrer/no cookies. Retain existing public/ordinary `bind` and 404/405 behavior. No implicit HEAD-to-GET. The fixed 400 comes from the matcher, never a user handler. Reject unsupported browser declarations at reviewed binding time. A future same-origin form redisplay must apply the same actual-target test to the matched POST before private processing; fixture predicate tests may feed a synthetic POST target without installing a POST matcher.

Inside existing `Scope.with_handler`, on a clean match enter `Reply.with_browser_entry` exactly once; it guards installing `with_frame` even if `Contract.handle` is reentered for that request. Inside, create a private once/active guard for the prepare-and-handler continuation. Check `Reply.check_browser_entry scope`, current scope and both guards and mark spent *before* calling prepare; close the active bit in finally on every exit. A saved continuation is invalid after frame exit even if scope is still Handling. A denied preparation calls no handler. Trusted fixture `with_frame` owns a separate typed Eio binding, resolves it only under live matching Handling, clears services/inputs in finally before draining; a renderer gets only approved immutable snapshots, opaque token handles/receipt and narrow scoped delivery functions. It cannot consult an expired frame, DB service or handler callback. No global lookup table or ordinary callback receives the frame.

Task 3 gates: wire fixture through bootstrap → matcher → guarded frame → ordinary handler → production writer. Check clean GET, bare and nonempty query, ordinary query-bearing GET, explicit HEAD/405 and malformed recognized HEAD. Reenter matcher and continuation before/as/after prepare, including after return and inherited cleanup. Count frame, prepare, charge, handler, operation and render separately; duplicate attempts add zero effects. Exercise frame teardown on normal return, denial, exception, cancellation, external inherited binding and foreign domain. Test-only counters are admission/order observations, independent of a real quota/session implementation.

## Task 4. Qualify the scoped provider and package boundary

Separate uninstalled fixture contract, transition bridge, root, adapter and ordinary handler. Only the fixture contract instantiates two distinct `Framework_crypto.Purpose(...)()` brands (e.g. `fixture.session`, `fixture.csrf`). Test-only opaque receipts contain original reservation, action, synthetic predecessor and fixed target/template with the exact candidate handles for issuance, or the specific session for clearing. Distinct issue and clear receipts cannot be interchanged. The fixture service can simulate success, ambiguous outcome or rollback and counts attempted effects. Bridge functions accept only their designated receipt and current reservation; compare physical reservation identity, validate exact origin and derive every target/pair from the receipt, never accept replacement data. No committed-receipt constructor, test hook, account brand or account service ships in installed HTTP or Kit.

```ocaml
(* Root to reviewed adapter, monomorphic at the fixture contract's brands. *)
type delivery = {
  session_cookie_value : Session.t Framework_crypto.Token.t ->
    (B.session_value, Framework_crypto.Error.t) result;
  csrf_value : Csrf.t Framework_crypto.Token.t ->
    (B.csrf_value, Framework_crypto.Error.t) result;
}
(* Reviewed fixture bridge. *)
val issue_plan : Reply.reservation -> committed_issue -> Reply.plan
val clear_plan : Reply.reservation -> committed_clear -> Reply.plan
```

The real-token credential pipeline uses only `Browser_fixture_bridge.issue_plan/clear_plan` for changing-cookie plans. The older uninstalled `Browser_writer_fixture` remains a distinct, inventoried low-level protocol fault injector for the existing wrong-effect, partial-export, concurrency and cancellation tests. Its inventoried callers use inert outputs; it has no crypto dependency or exporter. No component of the new credential pipeline may import it. Ordinary compilation must reject both private testing roles, and neither is installed. This keeps independent tests of the actual writer without widening the new receipt-bound bridge to accept arbitrary renderers or replacement data.

The ordinary fixture handler selects between an approved `Http.response option` and its own public response. Trusted preparation performs the synthetic operation and passes only the qualified inert ticket and a public selection choice to that handler. The separate contract, adapter, bridge and root CMIs own the frame, receipts and token brands and are hidden from the ordinary handler. No service closure, new private-data-bearing grant or account frame crosses into ordinary code in this fixture. This qualifies response selection; the real account service/command API remains a later design with its own observer controls.

Root creates per-request closures over the reviewed runtime and scope. Each checks live Writing, calls `Framework_crypto_bootstrap.Provisioning.token_to_wire` on the exact brand, checks Writing immediately on return before handling the resulting bytes, then passes success straight to the corresponding checked B constructor. Failed canonical checks give a fixed provider/delivery failure. The adapter receives just these two functions. No generic exporter, raw-string continuation, provisioning module, persistence codec, digest-as-bearer, master/seed capability or account-frame capture. Real provider tests use `with_runtime` and `Token.create` on disposable values; deterministic injected first/second export failure and cancellation probes are separately attributed. After the first export is ready and the second fails, capture zero classified output and both cookies absent.

**Qualification.** Pair literal positive controls with negative cases. For the real public classified response handle, hold its immutable ticket fields fixed in a restricted representation fixture, vary independently staged canaries, and exercise ordinary polymorphic compare/equality and `Hashtbl.hash`; show a deliberately payload-bearing control distinguishes canaries. Verify actual fields/closures by inspection and keep fixture access out of installed interfaces. Finite observer tests establish neither zeroization nor general information-flow security. Future account grants/commands/documents require independent tests against their actual representations.

Check parsed header fields and DOM contexts, each bearer/CSRF occurrence and approved projection, Location, errors, public/foreign output, and captured diagnostics with harmless canaries. Session may occur only as the issued session cookie; CSRF only as issued companion cookie and the one approved form field. Private body only in the approved projection. Scan fixed output/CLI/discovery channels that exist and distinguish unexercised account logs/metrics/DB. Cover both protected synthetic serialization and real loopback transport. Recheck ordinary access restrictions via direct and aliased owner, wrapped CMI, wire/serializer, manufactured tickets, unsafe representation observers, bootstrap and persistence negatives with lawful public type aliases and route controls.

Keep `(implicit_transitive_deps false)`, fatal warnings 8/74, checked wrapper/membership/CMT and the independent normal-alias-tracking compiler pass. Inventory new authority and individual issuer/serializer/bridge call sites in `config/trusted-modules.md`, update selected units in `config/http-boundary/dune` and checker expectations if new CMIs are emitted, retain `config/demo-boundary.json`'s three-facade layout, and keep normal executable link gated. No fixture library in opam/Kit install outputs. Check the installed library manifests and run independent `test/http_consumer/` and package-only Kit positive/authority-negative builds against development- and release-staged dependencies. Installed ordinary controls must run the complete supported pipeline, not an unchecked first Dune compilation. Attribute each negative to the gate that rejected it.

Use the local switch for development/release `dune build @all` and forced `dune runtest`; use owned disposable PG fixtures only. Author behavioral and compile regressions before the respective fixes, distinguish missing-signature REDs from observed failures, and use controlled behavioral discriminators where a private primitive is new. Preserve test evidence at the real writer in addition to focused harnesses. Never execute ordinary application initialization as a compiler check.

## What remains for real accounts

Permanent HTTP code enforces permissible representation, lifecycle, effects and serialization. Actual receipts require real repository validation and the confirmed outer `Unit_of_work.run` result. Mint tokens before locks, persist digests atomically, bind exact predecessor/account/session generation and action/target, release locks before rendering; unknown commit never authorizes issue/clear or automatic retry. Confirmed commit may lose delivery. A projection committed before revocation may be released once to the same live request; lock acquisition after revocation must deny. Exercise both orders and delayed credentials on independent processes against disposable private-socket PostgreSQL. Public facade, account ownership, redisplay authorization and zero business effects, quotas/429, real mutation routing/Origin/CSRF and browser admission are later qualification obligations.

Browser cookie testing needs owned listeners and a disposable profile. Same-host ports share cookie visibility. A distinct owned host and matched-host control are necessary for host-confidentiality evidence. Native account flows, redirected POST and privacy-suppression cases require real browser and DB effects; prior cookie-free Chrome preflight covers none of the account claims. Production requires a dedicated trusted cookie host across all ports and qualified authenticated PQ transport. Nothing here enables production ingress, TCP database access or RSA.

## Controller decisions after builder check

Under the user’s continuous-development authorization, use the bounded private HTTP milestone and keep token brands/receipts uninstalled fixtures. The first builder check identified same-request pre-entry siblings as distinct from descendants that inherited an entry binding. Require the private dynamic entry binding and live guard for staging and continuation admission, including after suspension; add the discriminating sibling/owner controls. This costs one restricted entry-check function and dynamic lookup, with no new ordinary capability. Static role-tagged literal destinations are sufficient for this fixture with exact call-site and output checks; they do not certify a real POST route. Use a registered GET path for the explicit POST405 control, preserving absent-path404. No further user-only product decision remains.
