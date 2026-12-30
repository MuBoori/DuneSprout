let dispatch_and_write ?(connection=Reply.Close) registry scope ingress output =
  let reply = Scope.with_handler scope (fun () -> Contract.handle registry scope ingress) in
  let connection = match connection with
    | Reply.Reuse when Scope.handler_failed scope -> Reply.Close
    | connection -> connection in
  let prepared = Reply.prepare ~connection scope ~head_only:(Ingress.meth ingress = "HEAD") reply in
  Output.send output ~authorize:(fun () -> Reply.authorize scope prepared) (Reply.wire prepared)
