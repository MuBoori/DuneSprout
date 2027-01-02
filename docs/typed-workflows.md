# Can one OCaml rule govern a ticket close?

Use [Framework_core.Workflow.Make](../lib/core/workflow.mli) to describe
which commands a ticket permits. The page renders the offers. A POST asks
for the same command on the current row. The interaction with PostgreSQL
still determines which concurrent change commits.

## The shared rule

Define the states and the commands in the repository. This example uses
the revision to distinguish two successive open states of the same ticket.

```ocaml
module Rule = struct
  type status = Open | Closing | Resolved | Duplicate | Cancelled
  type state = { id : int64; revision : int64; status : status }
  type target = int64 * int64
  type action = Close | Cancel | Reopen

  let target t = t.id, t.revision
  let equal_target (id, rev) (other, current) =
    Int64.equal id other && Int64.equal rev current
  let equal_action (a : action) b = a = b
  let actions t = match t.status with
    | Open -> [Close; Cancel]
    | Duplicate when t.revision < Int64.max_int -> [Reopen]
    | Duplicate | Closing | Resolved | Cancelled -> []
end

module Ticket = Framework_core.Workflow.Make (Rule)

let buttons ~form ticket =
  List.map (fun (offer : Ticket.offer) ->
    form offer.action offer.target) (Ticket.offers ticket)

let submit ~load ~write ~target ~action =
  Ticket.run ~target ~action ~denied:`Denied ~load
    ~perform:(fun (approved : Ticket.approval) -> write approved)
```

1. Use an authenticated read grant for the page. Render a protected form
   for each offer. Map its action to a declared route, with the target ID
   and revision in validated fields. A page supports 64 actions within
   the [response limits](application-skeleton.md).
2. Bind each protected POST route to a fixed action. Validate its fields,
   session, Origin and CSRF token. Within `Recipient.run_owned`, supply
   a loader that reads the target for the current owner, using the same
   decoder as the page. Return `Ok None` for an unavailable row. Map
   a denial to 403 and propagate database errors.
3. Keep the write function private to the repository. Accept only an
   approval and use its server-side offer and snapshot. Check the stored
   owner, identity, source state and revision in the conditional write.
   Dispatch any durable job in that same transaction. A stale write must
   roll back any dispatch.

Reopening needs a new revision. Keeping the upper bound in `Rule.actions`
withholds the button and denies a direct POST before the write callback.
The [compiled example test](../test/service_desk/test_approvals.py) exercises
both the last possible increment and an exhausted revision.

An offer cannot be used as an approval and application code cannot
construct either record directly. The type system does not make approvals
single-use, enforce the correctness of the loader or prevent code from
writing through an unrelated repository operation. Keep the module
instance, loaders and raw queries behind the repository interface.

The [executable matrix](../test/service_desk/test_transitions.ml) tests
agreement for allowed and forbidden actions, stale revisions, missing
rows and errors. [Negative compilation](../test/service_desk/test_approvals.py)
checks the private types. The [earlier prototype](verification/service-desk-maintenance.md)
allowed cancellation to split the view and handler rules. The rest of
this note records that prototype and the research protocol. A generator
remains a proposal.

## What to borrow

| Prior work | Decision for the desk |
| --- | --- |
| [Plasmeijer, Achten and Koopman, iTasks](https://www.mbsd.cs.ru.nl/publications/papers/2007/plar2007-ICFP07-iTasks.pdf) compose typed tasks into an interactive web application. | Derive available actions from the same function that admits work. Keep layout and wording editable. |
| [Strom and Yemini, Typestate](https://web4.ensiie.fr/~guillaume.burel/download/strom86typestate.pdf) distinguish operations by the object's current state. | Give `close` a narrow input type. Decode unknown stored state at the repository boundary. |
| [Atkey, Parameterised Notions of Computation](https://bentnib.org/param-notions.pdf) indexes computations by input and output state. | An indexed monad could check that successive steps fit together. This request ends before a worker starts, so defer that machinery. |
| [Honda, Vasconcelos and Kubo](https://filipendule.github.io/mgs/honda.vasconcelos.kubo.pdf) check compatible communication protocols. [Padovani's OCaml implementation](https://www.cambridge.org/core/journals/journal-of-functional-programming/article/simple-library-implementation-of-binary-sessions/D4F6DF42D95358937A5269A60193AAE6) checks endpoint reuse dynamically. | Two browser tabs can submit independently. Neither holds an exclusive channel to the row. Require durable intent and a conditional update. |

## Start with a handwritten ticket

The [Service Desk brief](../test/service_desk/TASK.md) calls a ticket
“Closed · Pending” while the worker prepares a receipt. Keep that behavior
for the original comparison. In the first follow-up, call this state
`Closing` and reserve `Closed` for a confirmed receipt.

One handwritten implementation stores a nullable `job_id` on each ticket.
Here is where the same facts recur.

| Fact | Handwritten decisions | What can share a definition |
| --- | --- | --- |
| Only open tickets can close | GET shows a button, POST checks for no job, update tests for no job | Share the first two. Keep the atomic predicate. |
| A receipt completes the ticket | List decodes the job and receipt, view chooses a label, close handler interprets the job field | Decode once per load. Match the decoded state exhaustively. |
| This is the same close | Dispatch and receipt lookup choose a job version and operation key | Bind both in one reviewed repository adapter. |
| The account owns the ticket and project | Account grant, owner filters, parent lookup, composite foreign key | Use one verified owner. Test authorization and database integrity independently. |

In `Desk.mli`, expose a nested module and a separate repository
operation. The browser supplies an ID parsed from the form. It cannot
construct a ticket snapshot or submit a plan for execution.

```ocaml
module Workflow : sig
  type open_ticket
  type pending
  type receipt
  type state = private Open of open_ticket | Closing of pending | Closed of receipt
  type plan = private Enqueue_receipt of open_ticket
  val close : open_ticket -> plan
  val action : state -> plan option
  val label : state -> string
end

val close : pool:Framework_db.Postgres.pool ->
  Account_service.Recipient.change Account_service.Recipient.grant ->
  int64 -> (unit, Framework_db.Error.t) result
```

Inside `Desk.ml`, use ordinary variants and hide the row decoder and plan
interpreter behind that interface. These are the pure definitions.

```ocaml
type open_ticket = Ticket of int64
type pending = { ticket_id : int64; job_id : int64 }
type receipt = Confirmed of pending
type state = Open of open_ticket | Closing of pending | Closed of receipt
type plan = Enqueue_receipt of open_ticket

let close ticket = Enqueue_receipt ticket

let action = function
  | Open ticket -> Some (close ticket)
  | Closing _ | Closed _ -> None

let label = function
  | Open _ -> "Open"
  | Closing _ -> "Closing"
  | Closed _ -> "Closed · Receipt ready"
```

For ticket 42, no job decodes to `Open (Ticket 42L)`. The GET offers
“Close” for `Some (Enqueue_receipt _)`. A committed job 91 without a
receipt decodes to `Closing {ticket_id=42L; job_id=91L}`. Only a matching
receipt lets the decoder wrap that pair in `Confirmed`. Both later states
return `None`. A missing or mismatched intent is a data error. A missing
receipt can also mean exhausted work.

[Private variants](https://ocaml.org/manual/5.3/privatetypes.html) allow
matching while withholding construction. Passing a receipt to
`Workflow.close` fails to type-check. A [GADT](https://ocaml.org/manual/5.3/gadts-tutorial.html)
could also index each transition by its source and destination. Neither
approach consumes a value. Calling `close` twice with the same open snapshot
still compiles. A privileged writer can also violate the decoder's assumptions.

The [executable example](../test/service_desk/test_workflow.py) compiles the
two snippets above with a test fixture that supplies each state. Run
`dune build @test/service_desk/runtest` through the pinned switch. It checks
the labels, available actions, snapshot reuse and four rejected clients.
The checked-in test covers the pure module only.

## What the prototype showed

In a separate copy of the [pilot](../test/service_desk/README.md) application,
the repository used this module to project a label and optional close ID
for the view. For a POST it loaded the signed-in owner's ticket again and
used the same action to plan dispatch. No plan came from the client.

With the original labels the refactor passed the 40 baseline checks. Then
we changed the pending label to “Closing” in one application expression,
updated the rendering test and changed the independent grader's expected
text. The adjusted 40 checks passed on disposable PostgreSQL 15.20. The
grader also confirmed that a receipt removed the button and replaying the
old form after completion still returned 403.

We also removed the runtime role's permission to update the ticket's job
column in the disposable cluster. The close returned 503. Both tickets
stayed open, and the evaluator counted zero jobs, work items and receipts.
After we restored permission, two concurrent closes produced one 303 and
one 403. The original submission and token counts exclude this follow-up.

That single edit was possible because the original repository already
distinguished pending and ready. This exercise changed the visible state.
It did not add a new stored state, exercise an upgrade or measure the cost
of adding a new constructor. The subsequent maintenance pilot began from
the original labels in all four apps. The applications and evaluator are
local research fixtures.

## Commit the ticket and job together

1. In a new [migration](../lib/migrate/migration.mli), use
   [`Schema.Owner_scoped.create`](../lib/db/schema.mli) for projects, then
   tickets with `~belongs_to:["project_id", projects]` and a nullable
   `job_id`. Generate the source with `make:migration`, review it and register
   it in Dune and the manifest. Register one
   [native job](../lib/queue/native/queue_native.mli) in `App_jobs.native`
   and check the storage migration order and worker in `dsprout inspect --json`.
   The foreign key protects the project link. It cannot prove the job matches.
2. Use [`Account_page.routes`](../examples/owner_notes/account_page.ml)
   and [`View.Form`](../lib/view/view.mli) with protected GET and POST,
   CSRF and origin checks. Render escaped text and one form per available
   action. Accept only a positive ticket ID for close. Reject malformed
   fields with 422. A hidden field or a visible button grants no authority.
3. Enter [`Recipient.run_owned`](../lib/auth/service/account_service.mli)
   with a change grant. In [`Work.with_access`](../lib/db/postgres.mli)
   read by verified owner and ID, decode, then call `Workflow.action` again.
   Deny missing, foreign or unavailable tickets with 403. The account lock
   serializes these recipient operations. Authorization is rechecked before commit.
4. End that access callback. For `Enqueue_receipt`, call
   `App_jobs.dispatch ~pool ~work` on the same work before taking ticket
   write locks.
   The prototype encodes the verified account and ticket IDs as two
   fixed-width 16-digit hexadecimal values. This assumes positive, stable
   IDs and one close per ticket.
   In a fresh access callback run `Owner_scoped.compare_and_set job_id`
   with `((owner,id),(None,Some job))`. Require one affected row.
   [PostgreSQL rechecks the predicate](https://www.postgresql.org/docs/15/transaction-iso.html#XACT-READ-COMMITTED)
   after a concurrent update at Read Committed. Return an error on zero
   rows or duplicate intent so the whole transaction rolls back. Map stale
   closes to 403. Keep storage failures distinct. Report success with 303
   only after confirmed commit.
5. After `Commit_unknown`, reconcile the owner row and `App_jobs.status` in
   a fresh authorized observation. Never replay blindly. The bounded worker
   commits its local effect with a [unique receipt](../lib/queue/native/native_schema.ml).
   On reload call `App_jobs.receipt_present` with that exact job, operation
   key and stored job ID. Replay skips a recorded effect. External delivery
   and eventual success remain outside this guarantee.

Keep the interpreter, pool and worker in [reviewed modules](../config/trusted-modules.md).
Only the protected browser adapter calls `Desk.close`. Ordinary views need
display data alone. A new writer with unrestricted database access would
require its own review.

## What would justify framework support?

Start with the single function above. If a second workflow repeats the
wiring, try a finite declaration of source, command, destination and typed
effect. Derive the action list, exhaustive interpreter cases, transition
test inputs and offline inspection from that declaration. A future generator
could propose a conditional update or a new row constraint for review.
An arbitrary OCaml predicate has no automatic SQL translation. Never change
an applied migration. Keep authorization, job registration and data upgrades
explicit.

Before promotion, require independent checks at each boundary.

- Compile clients that forge `Closed`, close a pending ticket or pass a read
  grant to `Desk.close`. Add a state and leave `label` incomplete. Require
  the expected diagnostics with warnings 8 and 74 fatal. Check direct queue
  access separately with the [artifact policy](../test/queue/test_producer_policy.py).
- Exercise every state against both the rendered action and a direct POST.
  Keep an independent table of expected outcomes. [`dsprout verify`](application-skeleton.md#one-cli-for-project-commands)
  runs development and release builds, tests, policy, examples and inspection.
  Starter checks alone do not exercise PostgreSQL.
- With disposable PostgreSQL, test two accounts, a [cross-owner link](../test/test_migrations.ml),
  two simultaneous closes (one 303, one 403, one job), a forced failure
  after dispatch (open, no job), stale updates, restart, worker replay,
  mismatched evidence and exhaustion. Check the stored rows as well as HTML.

## Withholding an action on a readable draft

The [installed notes rehearsal](verification/restore-drill.md#changing-one-submission-rule)
exercises a case the compiler missed. The original fixture offered submission
at the maximum revision, then rejected the increment in the write callback.
The first failing checks were a visible submit form and an HTTP 503 on
direct POST. Simply removing the offer also exposed a missing view case.
A draft with no allowed actions and no job still needs a readable page.

The fixture now maps that case to `Read_only`. The revision bound lives in
`Rule.actions`, so a fresh approval allows one safe increment. Once this
view exists, the rehearsal changes **one predicate**. No edits to the page,
POST handler, migration, query or worker are needed for that change. The
database still checks owner, revision and the absent job at write time.
The test covers a policy on existing fields. Adding a stored state or a
new input can still require schema, decoder and rendering changes.

## Five changes to compare

The [first round](verification/service-desk-maintenance.md) ran all five
changes with 20 fresh agents. It carried forward one usability regression
in both DuneSprout apps, and sessions shared a machine. For controlled
repetitions, use the protocol below. The [second exploratory round](verification/service-desk-replay.md)
used the framework API, the higher action limit and the same five briefs.

Freeze reviewed, idiomatic handwritten
desks for DuneSprout, Laravel Go and Laravel Rust that all pass the same
[40 checks](../test/service_desk/README.md). Keep the original submissions
and scores separate. Add a fourth arm that differs from handwritten
DuneSprout only by the proposed module. Track how the implementations
diverge as different agents maintain them.
All four start with two ticket states and a pending or ready receipt on
closed tickets. Give none of them the intermediate state shown above in
advance. Keep comparable tests and the same public behavior in all four.

| Step | Identical change in every arm | Independent check |
| --- | --- | --- |
| 1 | Show “Closing” until the worker confirms a receipt. | Restart mid-close. No second close form or accepted POST. Only the worker makes it “Closed”. |
| 2 | Require a close reason of “resolved” or “duplicate”. | Missing or unknown reason gives 422 and no job. Persist the reason and read older rows. |
| 3 | Allow the owner to cancel only an open ticket. | Race cancel against close. One wins with 303, the other gets 403. A cancelled ticket has no job. |
| 4 | Reopen only a closed duplicate. Start a fresh revision. | Reject stale forms. Close again with a new operation key. Preserve the previous receipt without showing it for the new revision. |
| 5 | Route new closes to receipt job v2. Drain v1 unchanged. | Upgrade with v1 pending. Each worker handles its version once. Replays leave one receipt per close. |

The one-column update above only covers the initial rule. Once cancellation
or reopening is possible, guard the complete source state and revision in
one [typed update](../lib/db/query.mli). Bind each receipt to its own close.

Apply the changes in order. Pin passing starting snapshots for each step
so one failed submission cannot contaminate the next. Use the same brief,
model, budget, tools, PostgreSQL fixtures and rotated order as the original
protocol. Retain all earlier checks except explicitly replaced expectations.
Freeze each first submission before independent grading. Run a balanced
pilot, then at least three independent rounds.

For each change record the rule, hand-edited sites, generated files, first
diagnostic and reproducer. Classify each distinct defect once by its first
detector. **Compiler** requires an actual type or exhaustiveness diagnostic.
**Test** requires a failing developer check. Identify policy checks separately
within this group. **Escaped** means the independent evaluator found the
defect after submission. Record clean changes and blocked probes separately.
Report counts per change and arm, including incomplete runs. The module earns
its place if it reduces repeated decisions without increasing escaped defects.
