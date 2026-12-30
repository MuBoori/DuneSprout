module Chain = Queue_chain_submission

let publish ?trace submitter id ~first ~value ~following ?on_success ?on_failure () =
  Chain.submit ?trace submitter id ~steps:(Chain.step first value :: following)
    ?on_success ?on_failure ()

let routed ?trace ?default submitter id ~first ~value ~second ~next ~destination
    ?on_success ?on_failure () =
  let steps = [Chain.Routed.step first value;Chain.Routed.step ~destination second next] in
  Chain.Routed.submit ?trace ?default submitter id ~steps ?on_success ?on_failure ()
