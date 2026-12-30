type mode = Summary | Count
type t = mode Queue_producer.t
type outcome = Queue_producer.outcome =
  | Committed of {phase : Queue_lifecycle.phase; receipt_present : bool}
  | Committed_pruned of {receipt_present : bool}
  | Not_observed | Conflict | Indeterminate | Invalid | Full | Commit_unknown | Unavailable

let declaration = function Ok value -> value | Error _ -> invalid_arg "invalid work item declaration"
let job =
  let codec = declaration (Queue_declaration.Codec.enum
    [Summary, "summary"; Count, "count"] ~equal:( = )) in
  declaration (Queue_declaration.declare ~name:"demo.process_work_item" ~version:1 ~codec)

let bind ~pool registry = Queue_producer.bind ~pool registry job Work_item_repository.adapter
let valid_request = Queue_producer.valid_request
let submit = Queue_producer.submit
let status = Queue_producer.status
let with_admission = Queue_producer.with_admission
let enqueue = Queue_producer.enqueue
