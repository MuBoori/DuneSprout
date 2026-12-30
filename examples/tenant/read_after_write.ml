module Notes = Tenant_notes
module Reader = Notes.Standby

let create_and_read ~writer ~reader ~key ~body =
  let create work =
    Result.map (fun (note : Notes.note) -> note.id)
      (Notes.create (Notes.in_work writer work) ~key ~body)
  in
  match Reader.run_fenced reader create with
  | Error error -> Error error
  | Ok (Reader.Committed_without_fence id) -> Ok (`Committed_without_fence id)
  | Ok (Reader.Fenced (id, fence)) ->
      match Reader.find_after reader fence id with
      | Ok note -> Ok (`Read (id, note))
      | Error Reader.Fence_lag -> Ok (`Waiting_for_replay (id, fence))
      | Error Reader.Fence_refused -> Ok (`Fence_refused id)
      | Error (Reader.Read_failed reason) -> Ok (`Read_failed (id, reason))
