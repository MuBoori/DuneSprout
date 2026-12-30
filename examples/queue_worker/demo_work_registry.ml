module B = Queue_bootstrap
let job = Demo_work_submission.job
let handle context _mode =
  if B.record_receipt context then B.Done else B.Retry

let binding = B.bind job handle
let registration = Queue_worker.Register (job, Demo_work_effect.prepare)
let registry = B.registry [B.Declare job] [binding]
let worker ~pool =
  Result.bind registry (fun registry ->
    Queue_worker.create ~pool registry [registration])
