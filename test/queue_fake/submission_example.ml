(* The same application function is linked by the fake and PostgreSQL fixtures. *)
let request submitter ~operation_id value ~delay_ms =
  Queue_submission.submit submitter ~operation_id value ~delay_ms
