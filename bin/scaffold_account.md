# Account development reference

Use these patterns with explicit module registration. See README.md for
bindings and role setup. For unusual cases check the installed interfaces.

## app/repositories

For transitions use Framework_core.Workflow.Make. Define Rule.actions once.
Render Workflow.offers. Inside run_owned use Workflow.run with an owner-scoped
load, an ID and revision target, and a conditional write in perform. A page
offer cannot authorize a write. Limit each page to 64 actions.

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

Use Sql_type.option for nullable columns. NULL compares safely. Return errors
to roll back including when a required update affects no row. The recipient
lock spans the transaction. Take owner only from the callback. Authorize
parent lookups before child inserts. Use config/owner-notes-grants.sql as
a pattern for granting only required columns and sequence USAGE.

## bootstrap

Open Account_page. Assume Files exposes list and an authorized rename. Define `render ~pool grant form` returning
`Ok (paragraphs, actions)`. Use let* for terminal (the DB result adapter),
text name caption, hidden name int64 and form suffix submit fields.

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

## app/jobs/app_jobs.ml

For receipt-only background work replace the initial empty native list with

```ocaml
let refresh = Queue_native.job ~name:"refresh" ~version:1
  ~handle:(fun _access ~operation_id:_ ~job_id:_ -> Ok ())
let native = [refresh]
```

The storage migration is automatically included. Check its order. The
operation_id must be globally unique and stable (32 lowercase hex characters).
Use G.run_owned ~pool grant (fun work owner -> ...) for multiple phases.
Use W.with_access ~pool work (fun a -> ...) per database phase. Dispatch
outside those callbacks before domain locks and store the returned int64 ID
atomically. The receipt commits with the handler. Keep evidence, including
completed jobs (4096 rows). No external I/O. Run queue:work refresh 1 with
the dedicated worker role. The final argument is the version, one claim per run.
