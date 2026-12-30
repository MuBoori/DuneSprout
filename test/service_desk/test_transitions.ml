type action = Close | Cancel | Reopen
type status = Open | Closing | Duplicate | Cancelled
type ticket = { id : int; revision : int; status : status }

module Desk = Framework_core.Workflow.Make (struct
  type state = ticket
  type target = int * int
  type nonrec action = action
  let target t = t.id, t.revision
  let equal_target (a,b) (c,d) = a = c && b = d
  let equal_action a b = a = b
  let actions t = match t.status with
    | Open -> [Close; Cancel]
    | Duplicate -> [Reopen]
    | Closing | Cancelled -> []
end)

let () =
  let target = 7, 3 in
  let calls = ref 0 in
  let run load action =
    calls := 0;
    Desk.run ~target ~action ~denied:`Denied ~load ~perform:(fun approved ->
      incr calls;
      assert (approved.offer.target = target && approved.offer.action = action);
      Ok approved.state)
  in
  let opened = {id=7; revision=3; status=Open} in
  let from state = run (fun key -> assert (key = target); Ok (Some state)) in
  List.iter (fun (status, expected) ->
    let state = {opened with status} in
    let ui = List.map (fun (o : Desk.offer) -> o.action) (Desk.offers state) in
    assert (ui = expected);
    List.iter (fun action ->
      let result = from state action in
      if List.mem action ui then assert (result = Ok state && !calls = 1)
      else assert (result = Error `Denied && !calls = 0)) [Close; Cancel; Reopen])
    [Open,[Close;Cancel]; Closing,[]; Duplicate,[Reopen]; Cancelled,[]];
  List.iter (fun current ->
    assert (from current Close = Error `Denied && !calls = 0))
    [{opened with id=8}; {opened with revision=4}; {opened with status=Closing}];
  assert (run (fun _ -> Ok None) Close = Error `Denied && !calls = 0);
  assert (run (fun _ -> Error `Offline) Close = Error `Offline && !calls = 0);
  assert (Desk.run ~target ~action:Close ~denied:`Denied
    ~load:(fun _ -> Ok (Some opened)) ~perform:(fun _ -> Error `Conflict) = Error `Conflict)
