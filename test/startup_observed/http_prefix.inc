module Framework_http_internal = struct
  include Framework_http_internal
  module Ingress = struct
    include Ingress
    let make_bound ~origin ~meth ~target ~headers ~body ~peer =
      let request = make_bound ~origin ~meth ~target ~headers ~body ~peer in
      if Option.is_some (Sys.getenv_opt "FRAMEWORK_TEST_NATIVE_INGRESS") && meth = "POST" then (
        let route = match target with "/login" -> "login" | "/logout" -> "logout" | _ -> "other" in
        let observed =
          List.filter_map (fun (key, value) -> if key = "origin" then Some value else None) headers in
        let classification = match observed with
          | [] -> "absent"
          | ["null"] -> "null"
          | [_] -> if matching_origin request then "own" else "foreign"
          | _ -> "multiple" in
        Events.report ("native.POST." ^ route ^ "." ^ classification));
      request
  end
end
module Eio = struct
  include Eio
  module Flow = struct
    include Eio.Flow
    let write flow buffers =
      (* The production writer has claimed the completed wire before this
         call. Hold that committed response before its first socket write. *)
      (match buffers with
      | head :: _ when String.starts_with ~prefix:"HTTP/1.1 " (Cstruct.to_string head) ->
        Events.report "status.enqueued";
        (match Sys.getenv_opt "FRAMEWORK_TEST_DROP_RELEASE" with
        | None -> ()
        | Some path -> while not (Sys.file_exists path) do Eio.Fiber.yield () done)
      | _ -> ());
      match write flow buffers with
      | value -> value
      | exception (Eio.Io _ as ex) -> Events.report "output.disconnected"; raise ex
  end
  module Net = struct
    include Eio.Net
    let listen ?reuse_addr ?reuse_port ~backlog ~sw net address =
      Events.report "listener.bind.called";
      let socket = listen ?reuse_addr ?reuse_port ~backlog ~sw net address in
      Events.report "listener.bind.ready";
      socket
    let accept ~sw socket =
      Events.before_accept ();
      let client = accept ~sw socket in
      Events.accepted ();
      client
    let run_server ~max_connections ~on_error socket handler =
      assert (max_connections = 32);
      Events.report "accept.loop";
      run_server ~max_connections ~on_error socket (fun flow peer ->
        Events.bracket "handler" (fun () -> handler flow peer))
  end
end
