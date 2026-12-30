(* Check the repository decisions at exact milliseconds. The process suite also
   checks ordinary overlapping reads and transactions that wait across a deadline. *)
let check () =
  let time n = Result.get_ok (Framework_db.Db_time.of_epoch_ms n) in
  let row : Session_repository.snapshot = {
    id=1L; digest=String.make 43 'A'; csrf_digest=String.make 43 'A';
    account_id=None; generation=0L; revision=1L; opened=time 1L; observed=time 1L;
    idle_end=time 100L; absolute_end=time 120L} in
  List.iter (fun row ->
    assert (not (Session_repository.expired row (time 99L)));
    assert (Session_repository.expired row (time 100L));
    assert (Session_repository.expired row (time 101L)))
    [row; {row with absolute_end=time 100L}];
  (* Predicate only: valid persisted rows require idle_end <= absolute_end, so
     idle expiry also holds at their absolute deadline. Isolate the absolute
     comparison with an in-memory vector that is never stored or accepted. *)
  let predicate_only = {row with idle_end=time 130L} in
  assert (not (Session_repository.expired predicate_only (time 119L)));
  assert (Session_repository.expired predicate_only (time 120L));
  let auth = {row with account_id=Some 1L; generation=1L; observed=time 5L} in
  assert (Session_repository.next_touch auth (time 5L) = Ok None);
  assert (Session_repository.next_touch auth (time 6L) = Ok (Some (2L, time 120L)));
  let touched = {auth with revision=3L; observed=time 7L; idle_end=time 120L} in
  assert (Session_repository.matches Authenticated_touches auth touched = Ok true);
  assert (Session_repository.matches Exact auth touched = Ok false);
  assert (Session_repository.live_at auth touched (time 99L));
  assert (not (Session_repository.live_at auth touched (time 100L)));
  assert (not (Session_repository.live_at auth touched (time 120L)));
  let other_digest = String.make 43 'Q' in
  List.iter (fun changed ->
    assert (Session_repository.matches Authenticated_touches auth changed = Ok false))
    [{touched with id=2L}; {touched with digest=other_digest}; {touched with csrf_digest=other_digest};
     {touched with account_id=Some 2L}; {touched with generation=2L}; {touched with opened=time 2L};
     {touched with absolute_end=time 121L; idle_end=time 121L}; {touched with revision=1L};
     {touched with observed=auth.observed}; {touched with idle_end=time 119L}]
