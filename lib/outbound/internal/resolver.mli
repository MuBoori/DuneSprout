type lookup = host:string -> port:int -> (string list, unit) result   (* raw addresses, in resolver order *)
val system : _ Eio.Net.t -> lookup
type t
(* [create] raises [Invalid_argument] unless [1 <= max_in_flight <= 256], or if
   an earlier [create] in this process used a different [max_in_flight]: the
   first call fixes the process-wide cap (spec S5). *)
val create : sw:Eio.Switch.t -> max_in_flight:int -> lookup -> t
type outcome = Addresses of string list | Failed | Timed_out | Overloaded
(* [resolve] raises [Invalid_argument] if [timeout_ms <= 0], and re-raises
   Eio's [Invalid_argument] if the client switch has finished or is used from
   another domain; it raises the switch's [Cancelled] if the client switch is
   cancelled. A slot is released on every one of these paths. *)
val resolve : t -> clock:_ Eio.Time.Mono.t -> timeout_ms:int -> host:string -> port:int -> outcome
val in_flight : unit -> int   (* process-wide: shared by every resolver (spec S5) *)
val lookups : t -> int
