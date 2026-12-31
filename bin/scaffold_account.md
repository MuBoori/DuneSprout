# Account development reference

Register modules explicitly. See README.md for roles.

## app/repositories

Framework_core.Workflow.Make shares Rule.actions. Render Workflow.offers
(64 actions max). In run_owned use Workflow.run with owner-scoped load, ID,
revision and conditional write. Always reauthorize.

Open Framework_db. Use G = Account_service.Recipient, W = Postgres.Work,
O = Schema.Owner_scoped and Q = Query. A public .mli can expose
`val list : pool:Postgres.pool -> G.read G.grant -> (item list, Error.t) result`.
Require G.change G.grant for mutations. Build query values once at module scope.

```ocaml
let ( let* ) = Result.bind
let files = Q.table "files"
let parent = Q.column files "folder_id" Sql_type.int64
let label = Q.column files "label" (Sql_type.text ~max_bytes:64 ())
let rows = O.select files (Q.pair (Q.field parent) (Q.field label)) ~limit:16
let list ~pool grant = G.access_owned ~pool grant (fun a owner ->
  W.collect a rows owner)  (* (id,(folder_id,label)) list *)
```

| Query | Call inside access_owned | Result on success |
|---|---|---|
| O.count t | W.find a query owner | int64 |
| O.find t (Q.field c) | W.find_opt a query (owner,id) | value option |
| O.insert c | W.find a query (owner,value) | generated ID |
| O.insert_pair c d | W.find a query (owner,(x,y)) | generated ID |
| O.compare_and_set c | W.exec a query ((owner,id),(old,next)) | affected count |

Use Sql_type.option for nullable columns. Return errors to roll back, including
missed updates. Take owner only from the callback. Authorize parents before
inserting children. See config/owner-notes-grants.sql for minimal grants.

## bootstrap

Open Account_page. Use terminal for DB results. Return paragraphs and actions.

```ocaml
let render ~pool grant form =
  let* files = terminal (Files.list ~pool grant) in
  let rec actions acc = function
    | [] -> Ok (List.rev acc)
    | (id,_) :: rest ->
        let* key = hidden "id" id in
        let* label = text "label" "New name" in
        let* edit = form "rename" "Rename" [key;label] in
        actions (edit::acc) rest in
  let* edits = actions [] files in
  Ok (List.map (fun (_,(_,name)) -> name) files, edits)

let routes ~pool ~select ~with_frame ~current =
  let posts = [
    "rename", ["id";"label"], (fun pool grant fields ->
      let* id = field positive "id" fields in
      let* value = field label "label" fields in
      terminal (Files.rename ~pool grant id value))
  ] in
  Account_page.routes ~slug:"files" ~title:"Files" ~introduction:"Your files"
    ~render ~posts ~pool ~select ~with_frame ~current ()
```

label rejects invalid UTF-8, controls before trimming, line separators and
blank strings. positive accepts canonical positive decimal int64. Errors map
to 422 for input, 403 for Error.Not_found and 409 for Error.Conflict.

See bootstrap/owner_notes_browser.ml for typed create and update with 160-byte notes.
For up to 8 fields use `Framework_core.Recipient_form.Extended.declare ["detail",256]`
with all byte caps, then `Account_service.Input.declared_form limits schema`
with matching Validation fields. Reject Error or None at startup. Pass
`~forms:[form_post "save" form save]` where save takes pool, grant and decoded input.
Check with `dsprout --check-recipient-form --extended --field detail:256 --json`.
Allow 256 UTF-8 bytes per value, 2048 total, 8192 encoded including CSRF.

## app/jobs/app_jobs.ml

Receipt-only job

```ocaml
let refresh = Queue_native.job ~name:"refresh" ~version:1
  ~handle:(fun _access ~operation_id:_ ~job_id:_ -> Ok ())
let native = [refresh]
```

Check automatic migration order. Use a stable globally unique operation_id
(32 lowercase hex characters).
Use G.run_owned ~pool grant (fun work owner -> ...) for multiple phases.
Use W.with_access ~pool work (fun a -> ...) per database phase. Dispatch
outside those callbacks before domain locks and store the returned int64 ID
atomically. The receipt commits with the handler. Keep evidence, including
completed jobs (4096 rows). No external I/O. Run queue:work refresh 1 with
the dedicated worker role. The final argument is the version, one claim per run.
