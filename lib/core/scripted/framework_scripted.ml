module Fiber = Eio.Fiber
module Promise = Eio.Promise
module Fd = Eio_unix.Fd

(* An empty pipe is always ready for writing: once a wait for it returns, Eio has
   looked at the descriptors (as in the process runner). *)
let with_look use =
  let reader, writer = Unix.pipe ~cloexec:true () in
  Fun.protect ~finally:(fun () -> Unix.close reader; Unix.close writer)
    (fun () -> use (fun () -> Eio_unix.await_writable writer))

module Clock = struct
  type 'limit wait = { due : Mtime.t; limit : 'limit option; wake : unit Promise.u }

  type 'limit t = {
    mutable now : Mtime.t;
    mutable waits : 'limit wait list;  (* by due time, then in the order in which they began *)
    mutable passed : 'limit list;
    changed : Eio.Condition.t;         (* a wait began, or the clock moved *)
  }

  let create () =
    { now = Mtime.of_uint64_ns 1_000_000_000L; waits = []; passed = []; changed = Eio.Condition.create () }

  let now t = t.now
  let waits t = List.map (fun wait -> wait.limit, wait.due) t.waits

  let rec insert wait = function
    | first :: rest when Mtime.compare first.due wait.due <= 0 -> first :: insert wait rest
    | rest -> wait :: rest

  let has_passed t = function
    | Some limit when not (List.mem limit t.passed) -> t.passed <- limit :: t.passed
    | Some _ | None -> ()

  let move t due =
    let over, left = List.partition (fun wait -> Mtime.compare wait.due due <= 0) t.waits in
    t.now <- due;
    t.waits <- left;
    List.iter (fun wait -> has_passed t wait.limit; Promise.resolve wait.wake ()) over;
    Eio.Condition.broadcast t.changed

  (* Eio rounds each length down to nanoseconds, so due times that should be equal
     can be a few apart. Whether one has come, or comes first, is asked only here. *)
  let rounding = Mtime.Span.of_uint64_ns 1_000L
  let due_by moment due =
    Mtime.compare due moment <= 0 || Mtime.Span.is_shorter (Mtime.span moment due) ~than:rounding
  let later one other = if Mtime.is_later one ~than:other then one else other

  let sleep_until t limit due =
    if due_by t.now due then (has_passed t limit; move t (later due t.now); Fiber.yield ())
    else
      let woken, wake = Promise.create () in
      let wait = { due; limit; wake } in
      t.waits <- insert wait t.waits;
      Eio.Condition.broadcast t.changed;
      Fun.protect (fun () -> Promise.await woken)
        ~finally:(fun () -> t.waits <- List.filter (fun other -> other != wait) t.waits)

  let mono (type limit) ?limit (t : limit t) : Eio.Time.Mono.ty Eio.Std.r =
    let module Mono = struct
      type nonrec t = limit t
      type time = Mtime.t
      let now = now
      let sleep_until t due = sleep_until t limit due
    end in
    Eio.Resource.T (t, Eio.Time.Pi.clock (module Mono))

  let advance t seconds =
    match Option.bind (Mtime.Span.of_float_ns (seconds *. 1e9)) (Mtime.add_span t.now) with
    | None -> invalid_arg "Framework_scripted.Clock.advance"
    | Some due ->
        move t (List.fold_left (fun last wait -> if due_by due wait.due then later wait.due last else last) due t.waits);
        (* The woken fibers are in the run queue before this one. *)
        Fiber.yield ()

  (* A count of rounds of Eio's scheduler, not of time: a look returns only when
     Eio has served what was ready and has come to the descriptors again, so a
     slow or loaded machine makes the looks slower and no less good. The engines
     need up to 4 rounds to take what was written and to begin the next wait: with
     3, output over a run's cap was taken for silence (macOS, posix). *)
  let looks = 20

  let pass t ~within limit =
    let first limit = List.find_opt (fun wait -> wait.limit = Some limit) t.waits in
    let found () =
      if List.mem within t.passed then Some None
      else match first limit, first within with
        | Some wait, Some last -> Some (Some (wait, last))
        | _ -> None in
    let stays wait = List.memq wait t.waits in
    let rec from () = match Eio.Condition.loop_no_mutex t.changed found with
      | None -> `Within
      | Some (wait, last) ->
          let still () = stays wait && stays last in
          let rec steady left look = left = 0 || (look (); still () && steady (left - 1) look) in
          if not (with_look (steady looks)) then from ()
          else if due_by wait.due last.due then (move t last.due; `Within)
          else (move t wait.due; `Passed) in
    from ()

  let rec silence t ~within limit = match pass t ~within limit with
    | `Passed -> silence t ~within limit
    | `Within -> Fiber.await_cancel ()
end

module Process = struct
  type t = { arguments : string list; descriptors : (int * Fd.t) list }
  type step = t -> Eio.Process.exit_status

  let number = 0x7fffffff
  let arguments t = t.arguments

  let using t number use = match List.assoc_opt number t.descriptors with
    | Some fd -> Fd.use_exn "scripted process" fd use
    | None -> invalid_arg "Framework_scripted.Process: no such descriptor"

  let rec when_ready await call fd =
    await fd;
    try call fd with Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _) -> when_ready await call fd

  let read_exactly t number length =
    let buffer = Bytes.create length in
    using t number (fun fd ->
      let rec from offset = if offset < length then
          match when_ready Eio_unix.await_readable (fun fd -> Unix.read fd buffer offset (length - offset)) fd with
          | 0 -> raise End_of_file
          | n -> from (offset + n) in
      from 0);
    Bytes.unsafe_to_string buffer

  let drain t number =
    let buffer = Bytes.create 65536 in
    using t number (fun fd ->
      while when_ready Eio_unix.await_readable (fun fd -> Unix.read fd buffer 0 (Bytes.length buffer)) fd > 0 do () done)

  let write t number text =
    let length = String.length text in
    using t number (fun fd ->
      let rec from offset = if offset < length then
          from (offset + when_ready Eio_unix.await_writable
                           (fun fd -> Unix.single_write_substring fd text offset (length - offset)) fd) in
      from 0)

  type child = { status : Eio.Process.exit_status Promise.t; kill : int Promise.u }

  module Child = struct
    type t = child
    type tag = [ `Generic | `Unix ]
    let pid _ = number
    let await child = Promise.await child.status
    let signal child signal = if signal <> 0 then ignore (Promise.try_resolve child.kill signal : bool)
  end

  (* A pipe's end must not block the domain. The engine has closed its own copy of
     that end, so the flag concerns nobody else. Another file is left as it is. *)
  let duplicate ~sw fd =
    let copy = Fd.of_unix ~sw ~close_unix:true (Fd.use_exn "duplicate" fd (fun fd -> Unix.dup ~cloexec:true fd)) in
    Fd.use_exn "duplicate" copy (fun fd -> if (Unix.fstat fd).st_kind = Unix.S_FIFO then Unix.set_nonblock fd);
    copy

  type raised = exn -> Printexc.raw_backtrace -> unit
  type player = { step : step; raised : raised }

  let telling raised work = try work () with
    | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
    | fault ->
        let trace = Printexc.get_raw_backtrace () in
        raised fault trace;
        Printexc.raise_with_backtrace fault trace

  module Manager = Eio_unix.Process.Make_mgr (struct
    type t = player

    (* The duplicates belong to the switch as well, for the case that something
       fails before the step begins. A daemon, because the switch must not wait
       for a silent step: it cancels it. *)
    let spawn_unix { step; raised } ~sw ?cwd:_ ?pgid:_ ?uid:_ ?gid:_ ?login_tty:_ ~env:_ ~fds ~executable:_ arguments =
      telling raised @@ fun () ->
      Eio.Switch.check sw;
      let status, finish = Promise.create () and killed, kill = Promise.create () in
      let ended how = ignore (Promise.try_resolve finish how : bool) in
      Eio.Switch.on_release sw (fun () -> ended (`Signaled Sys.sigkill));
      let descriptors = List.map (fun (number, fd, _) -> number, duplicate ~sw fd) fds in
      Fiber.fork_daemon ~sw (fun () ->
        ended (Fun.protect ~finally:(fun () -> List.iter (fun (_, fd) -> Fd.close fd) descriptors) (fun () ->
          Fiber.first (fun () -> `Signaled (Promise.await killed)) (fun () -> telling raised (fun () -> step { arguments; descriptors }))));
        `Stop_daemon);
      Eio.Resource.T ({ status; kill }, Eio.Process.Pi.process (module Child))
  end)

  let manager ?(raised = fun _ _ -> ()) step : Eio_unix.Process.mgr_ty Eio.Std.r =
    Eio.Resource.T ({ step; raised }, Eio_unix.Process.Pi.mgr_unix (module Manager))
end
