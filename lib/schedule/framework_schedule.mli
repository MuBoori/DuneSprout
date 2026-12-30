(** Compiled UTC intervals and zoned wall-clock schedules for typed queue jobs. *)
type 'a t
type entry = Entry : 'a t -> entry
type catalog
type error = Invalid_declaration | Duplicate_name | Duplicate_slot | Too_many

(** Cadence is anchored to the Unix epoch in whole UTC minutes. The optional
    half-open window uses UTC minute-of-day and may wrap across midnight.
    The immutable payload is selected by reviewed source. *)
val create : slot:int -> name:string -> every_minutes:int -> ?window:(int * int) ->
  job:'a Queue_declaration.job -> 'a -> ('a t, error) result

(** Immutable named zones from a reviewed IANA data snapshot. Lookup is a
    bounded allowlist and performs no operating-system or network access. *)
module Timezone : sig
  type t

  (** Canonical names and explicit IANA alias-to-canonical mappings in
      bytewise order. Alias lookup returns the canonical zone and pin. *)
  val names : unit -> string list
  val aliases : unit -> (string * string) list
  val find : string -> t option
  val name : t -> string
  val release : string
  val checksum : t -> string
  val coverage : t -> int64 * int64
  val local_minute : t -> minute:int64 -> int option
end

(** A daily local wall time. Spring gaps are skipped. On a fold, only the
    earliest UTC minute is eligible, even if the runner missed it. *)
val create_daily : slot:int -> name:string -> zone:Timezone.t -> hour:int ->
  minute:int -> job:'a Queue_declaration.job -> 'a -> ('a t, error) result

type weekday = Monday | Tuesday | Wednesday | Thursday | Friday | Saturday | Sunday

module Days : sig
  type t

  (** Nonempty sets in Monday-to-Sunday order. [of_list] accepts one to
      seven entries and collapses repeated days. *)
  val of_list : weekday list -> t option
  val one : weekday -> t
  val weekdays : t
  val weekends : t
  val to_list : t -> weekday list
  val mem : weekday -> t -> bool
end

(** The day restriction applies to the civil date in the selected zone.
    Gap, fold and coverage rules are the same as for [create_daily]. *)
val create_weekly : slot:int -> name:string -> zone:Timezone.t -> days:Days.t ->
  hour:int -> minute:int -> job:'a Queue_declaration.job -> 'a -> ('a t, error) result

val weekly_on : slot:int -> name:string -> zone:Timezone.t -> day:weekday ->
  hour:int -> minute:int -> job:'a Queue_declaration.job -> 'a -> ('a t, error) result

(** Run on a local day in [1..31]. Short months skip an absent day. *)
val monthly_on : slot:int -> name:string -> zone:Timezone.t -> day:int ->
  hour:int -> minute:int -> job:'a Queue_declaration.job -> 'a -> ('a t, error) result

(** Run on the last civil date in each local month. Gap and fold handling
    follows [create_daily]. *)
val last_day_of_month : slot:int -> name:string -> zone:Timezone.t ->
  hour:int -> minute:int -> job:'a Queue_declaration.job -> 'a -> ('a t, error) result

val name : 'a t -> string
val slot : 'a t -> int
val checksum : 'a t -> string
val job : 'a t -> 'a Queue_declaration.job
val payload : 'a t -> ('a, error) result

(** [covers] distinguishes an unsupported UTC minute from an in-range minute
    that is not due. Named-zone coverage is half-open. *)
val covers : 'a t -> minute:int64 -> bool
val due : 'a t -> minute:int64 -> bool

val catalog : entry list -> (catalog, error) result
val find : catalog -> string -> entry option

(** Offline metadata in schedule-name order. Omits the configured payload. *)
val discover : catalog -> Yojson.Basic.t
