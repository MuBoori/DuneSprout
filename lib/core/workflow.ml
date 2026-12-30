module type Rule = sig
  type state
  type target
  type action
  val target : state -> target
  val equal_target : target -> target -> bool
  val equal_action : action -> action -> bool
  val actions : state -> action list
end

module Make (R : Rule) = struct
  type offer = { target : R.target; action : R.action }
  type approval = { offer : offer; state : R.state }

  let offers state =
    let target = R.target state in
    List.map (fun action -> {target; action}) (R.actions state)

  let run ~target ~action ~denied ~load ~perform =
    match load target with
    | Error e -> Error e
    | Ok None -> Error denied
    | Ok (Some state) ->
        match List.find_opt (fun offer ->
          R.equal_target offer.target target && R.equal_action offer.action action)
          (offers state) with
        | None -> Error denied
        | Some offer -> perform {offer; state}
end
