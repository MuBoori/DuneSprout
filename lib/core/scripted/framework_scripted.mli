(** Restricted parts of the test doubles (outbound-03): a monotonic clock that
    stands still, and a process manager that starts nothing. Ordinary
    application code cannot name this module (policy root [Framework_scripted]),
    and no production executable links it.

    One clock belongs to one call or one run. It and the steps that move it are
    used in one domain; two clocks share nothing, so other calls and runs can go
    on beside it, also in other domains. *)

(** Eio rounds each length down to nanoseconds, so two moments that should be the
    same can be a few apart. In everything below, two due times less than 1
    microsecond apart are the same moment; limits are whole milliseconds. *)

module Clock : sig
  (** A clock whose waits can carry a name of type ['limit], which should be a
      type of constant constructors: names are compared with [=]. *)
  type 'limit t

  val create : unit -> 'limit t

  (** [mono ?limit t] is [t] as a clock of Eio. A wait on it is one for [limit],
      if that is given: the mark is a part of the wait itself. Without [limit]
      the wait has no name, and only a move for another reason ends it. A wait
      whose due time has come ends at once and counts as passed; the clock then
      stands at that time or after it, as Eio promises. *)
  val mono : ?limit:'limit -> 'limit t -> Eio.Time.Mono.ty Eio.Std.r

  val now : _ t -> Mtime.t

  (** The waits that have not ended, by due time and then in the order in which
      they began. A move wakes them in this order. *)
  val waits : 'limit t -> ('limit option * Mtime.t) list

  (** [advance t seconds] moves the clock by the whole length and wakes every wait
      that is due by then, the end included. It does not stop at a limit: a wait
      for the total limit that is due on the way is woken by the same move, and
      the clock then stands after it. The woken fibers run before [advance]
      returns, and when one of them cancels the caller, [advance] raises for that.
      So the total limit of a call ends a backoff or an attempt that would last
      until then or longer. *)
  val advance : _ t -> float -> unit

  (** [pass t ~within limit] lets one limit pass: it waits until there is a wait
      for [limit] and one for [within], and moves the clock to the due time of the
      first ([`Passed]), or to that of the second when it is earlier or equal
      ([`Within]). Once [within] has passed it moves nothing and is [`Within] at
      once.

      It moves only when Eio has looked at the descriptors 20 times and both waits
      are still the same ones. So the engine has by then taken what was written
      before [pass] was called. If it took something and began a new wait for
      [limit], the looks start again with that one.

      It waits for as long as no such wait begins, which only a cancellation ends.
      It has no limit in real time. *)
  val pass : 'limit t -> within:'limit -> 'limit -> [ `Passed | `Within ]

  (** Silence: [pass] again and again, for an engine that began a new wait
      because it had made progress, and nothing more once [within] has passed. It
      only ends by cancellation. *)
  val silence : 'limit t -> within:'limit -> 'limit -> 'a
end

module Process : sig
  (** What a step has of the process that it plays: the arguments and duplicates
      of the descriptors that the engine gave, by the number that the process
      would see. *)
  type t

  (** A step plays one process and gives its exit status. It runs in a fiber on
      the switch of the spawn and is cancelled with it, or when the engine signals
      it. It must not protect itself from cancellation. An exception from it fails
      that switch: a fault of a double is not the fault of a process. *)
  type step = t -> Eio.Process.exit_status

  (** A process manager on which each spawn runs the step and starts nothing. The
      executable, the directory and the environment are ignored. The step's
      duplicates are closed when it ends, before its exit status is known, and
      when it is cancelled. A signal ends the step with [`Signaled]. When the
      switch ends first, the status is [`Signaled Sys.sigkill], as with a real
      process.

      [raised] is told of each exception of the double itself, before the engine
      sees it: from the step, and from the start of the process, which needs one
      free descriptor for each that the engine gives. An engine may take the
      latter for a program that could not be started, so a double has to keep
      what it is told here. A cancellation is not told. [raised] must not raise or
      wait: its exception would take the place of the one that it is told. *)
  val manager : ?raised:(exn -> Printexc.raw_backtrace -> unit) -> step -> Eio_unix.Process.mgr_ty Eio.Std.r

  (** The process number of every step: no process can have it on Linux or macOS,
      and it is neither a group nor every process for the system. *)
  val number : int

  val arguments : t -> string list

  (** The descriptor is given by its number. Each function raises
      [Invalid_argument] for one that the engine did not give. *)

  (** [read_exactly t fd length] raises [End_of_file] when there is less. *)
  val read_exactly : t -> int -> int -> string

  (** Reads to the end and keeps nothing. *)
  val drain : t -> int -> unit

  val write : t -> int -> string -> unit
end
