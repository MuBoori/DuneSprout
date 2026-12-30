module Admission = struct
  include Admission
  let of_pool pool = Events.outcome "admission.create" (fun () -> of_pool pool)
end
module Account_service = struct
  include Account_service
  let create ~pool ~admission ~token_runtime ~password_runtime ~dummy =
    Events.outcome "service.create" (fun () ->
      create ~pool ~admission ~token_runtime ~password_runtime ~dummy)
end
module Framework_crypto = struct
  include Framework_crypto
  module Password = struct
    include Password
    let hash runtime input = Events.outcome "dummy.hash" (fun () -> hash runtime input)
  end
end
module Framework_crypto_bootstrap = struct
  include Framework_crypto_bootstrap
  module Provisioning = struct
    let exports = Atomic.make 0
    let token_to_wire runtime token =
      let ordinal = Atomic.fetch_and_add exports 1 + 1 in
      let failure = Sys.getenv_opt "FRAMEWORK_TEST_DELIVERY" in
      match failure, ordinal with
      | Some "first-unavailable", 1 | Some "second-unavailable", 2 ->
          Events.report "export.unavailable"; Error Framework_crypto.Error.Provider_unavailable
      | _ ->
          let result = Framework_crypto_bootstrap.Provisioning.token_to_wire runtime token in
          Events.report "export.returned";
          if failure = Some "deadline" && ordinal = 1 then Eio.Fiber.await_cancel ()
          else (
            (match Sys.getenv_opt "FRAMEWORK_TEST_DELAY_RELEASE", ordinal with
             | Some path, 1 ->
                 Events.report "export.held";
                 while not (Sys.file_exists path) do Eio.Fiber.yield () done;
                 Events.report "export.released"
             | _ -> ());
            result)
  end
  module Admission = struct
    include Admission
    let token = Atomic.make None and password = Atomic.make None
    let create ~workers ~max_waiting =
      let slot = match workers, max_waiting with
        | 1, 8 -> token | 1, 2 -> password | _ -> failwith "unexpected shared budget" in
      Result.map (fun budget ->
        assert (Atomic.compare_and_set slot None (Some budget));
        Events.report "budget.created";
        budget) (create ~workers ~max_waiting)
  end

  let observe ~workers ~max_waiting acquire fn =
    let label = match workers, max_waiting with
      | 1, 8 -> "tokens" | 1, 2 -> "passwords" | _ -> failwith "unexpected account worker budget" in
    Events.bracket label (fun () -> acquire (fun runtime ->
      Events.report (label ^ ".entered");
      Fun.protect (fun () -> fn runtime) ~finally:(fun () -> Events.report (label ^ ".leaving"))))

  let with_runtime ~domain_mgr ~workers ~max_waiting fn =
    observe ~workers ~max_waiting (with_runtime ~domain_mgr ~workers ~max_waiting) fn

  let with_shared_runtime ~domain_mgr ~admission ~workers ~max_waiting fn =
    let expected = if max_waiting = 8 then Admission.token else Admission.password in
    assert (Option.get (Atomic.get expected) == admission);
    Events.report "shared.runtime";
    let callback = if max_waiting = 2 then (fun rt -> Workspace_probe.with_runtime rt fn) else fn in
    observe ~workers ~max_waiting (with_shared_runtime ~domain_mgr ~admission ~workers ~max_waiting) callback
end
module Framework_db = struct
  module Postgres = struct
    include Framework_db.Postgres
    let with_pool ~stdenv config fn =
      Events.bracket "pool" (fun () -> with_pool ~stdenv config (fun pool ->
        Events.report "pool.entered";
        if Option.is_some (Domain.DLS.get Events.owner) then
          Events.report (Printf.sprintf "pool.budget.%d.%d" (Config.max_connections config) (Config.max_waiting config));
        fn pool))
  end
end
