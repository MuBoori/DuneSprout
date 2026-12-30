(* Dune compiles the exact Admission implementation again without its installed
   signature, solely for this test worker and the legacy fixture descriptors. *)
module Tables = struct
  include Storage_quota_model
  let gate_key = Q.Key.unique gate_id
  let gate_value = 1L
  let by_key = Q.Key.unique key
  let valid_value scope value =
    (scope = 'p' || scope = 'i') &&
    String.for_all (function 'a'..'z' | '0'..'9' | '-' | '_' -> true | _ -> false) value
end

module Repo = Fixture_coordinator.Coordinator (Tables)
type policy = Fixture_coordinator.policy = {
  generation : int64;
  capacity : int;
  width_ms : int64;
  global_limit : int;
  peer_limit : int;
  identifier_limit : int;
  sweep_size : int;
}

type t = Repo.t
type decision = Fixture_coordinator.decision = Admitted | Exhausted of int

let of_pool = Repo.of_pool
let reserve = Repo.reserve
let sweep t = Repo.with_gate t (fun a ~count ~removed ~cutoff ->
  Result.map (fun now -> count, now, removed) (Repo.sample_after a cutoff))
let due_count pool epoch =
  let open Framework_db in
  let ( let* ) = Result.bind in
  let* cutoff = Db_time.of_epoch_ms epoch in
  let* rows = Postgres.use pool (fun session -> Postgres.collect session (Repo.due 2) cutoff) in
  Ok (List.length rows)
