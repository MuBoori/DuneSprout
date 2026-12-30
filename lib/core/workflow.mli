(** Derive the actions shown on a page and the actions admitted on POST
    from the same rule. Keep state, targets and actions immutable. *)

module type Rule = sig
  type state
  type target
  type action
  val target : state -> target
  (** Include the record identity and any revision used to reject stale forms. *)

  val equal_target : target -> target -> bool
  val equal_action : action -> action -> bool
  val actions : state -> action list
  (** Pure, ordered list of allowed actions, once each. *)
end

module Make (R : Rule) : sig
  type offer = private { target : R.target; action : R.action }
  type approval = private { offer : offer; state : R.state }

  val offers : R.state -> offer list
  (** Render one form per offer. An offer cannot authorize a write. *)

  val run :
    target:R.target -> action:R.action -> denied:'e ->
    load:(R.target -> (R.state option, 'e) result) ->
    perform:(approval -> ('a, 'e) result) -> ('a, 'e) result
  (** Load current state once. Missing rows, target mismatches and actions
      absent from [offers] return [Error denied]. Propagate load and write
      errors. Use the approved server-side action and target in [perform].

      Run inside an authenticated owner transaction. Scope [load] to that
      owner and guard the write against concurrent changes. An approval is
      evidence about a snapshot, not a lock or a single-use capability. *)
end
