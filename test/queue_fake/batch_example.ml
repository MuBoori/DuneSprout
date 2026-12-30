module Batch = Queue_batch_submission

let request ?trace ?failure submitter id ~first ~second ~success =
  Batch.submit ?trace submitter id ~members:[first;second] ~on_success:success ?on_failure:failure ()

let routed ?trace ?default ?success submitter id ~first ~second ~failure =
  Batch.Routed.submit ?trace ?default submitter id ~members:[first;second] ?on_success:success ~on_failure:failure ()
