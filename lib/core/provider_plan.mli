(** Dependency-ordered provider composition over an explicit owning switch.
    Bootstrap supplies the runtime operations. *)
module type Switch = sig
  type t
  val run : (t -> 'a) -> 'a
  val check : t -> unit
  val on_release : t -> (unit -> unit) -> unit
  val propagate_release_error : exn -> bool
end

(** Named, typed descriptions for reviewed composition roots. *)
module type Graph = sig
  type switch
  type 'a provider
  type 'a key
  type 'a dependencies
  type binding
  type error =
    | Too_many_bindings
    | Duplicate_binding of string
    | Missing_dependency of {provider:string option; dependency:string}
    | Dependency_cycle of string list

  (** Create a distinct typed identity with an authored provider name. Names
      are 1–64 ASCII bytes. The first is [a-z], subsequent bytes may also
      be digits, underscores, hyphens or dots. *)
  val key : string -> 'a key
  val constant : 'a -> 'a dependencies
  val require : 'a key -> 'a dependencies

  (** Evaluate the two recipes left to right during provider execution.
      At construction, a recipe exceeding 64 key occurrences or 255
      expression nodes raises [Invalid_argument]. Repeated keys count
      toward the occurrence limit. *)
  val map2 : ('a -> 'b -> 'c) -> 'a dependencies -> 'b dependencies -> 'c dependencies

  val binding : 'a key -> needs:'b dependencies ->
    acquire:('b -> sw:switch -> ('a,unit) result) -> release:('a -> unit) -> binding

  (** Validate up to 64 bindings without executing callbacks. Validate the
      entire catalog, including unused bindings. Report size, duplicate,
      missing, then cycle errors in that precedence, traversing names in
      ascending ASCII order and checking root references after binding
      references. A cycle path repeats its starting name at the end.

      A successful plan acquires only the requested transitive closure,
      once per key and in dependency order, with a fresh scope each run.
      Diagnostics carry only validated provider names. *)
  val compile : binding list -> 'a dependencies -> ('a provider,error) result
end

module Make (Switch : Switch) : sig
  type error = Duplicate_provider of string | Unavailable_provider of string | Cleanup_failed of string
  type 'a provider

  val return : 'a -> 'a provider
  val bind : 'a provider -> ('a -> 'b provider) -> 'b provider
  val resource : name:string -> acquire:(sw:Switch.t -> ('a,unit) result) ->
    release:('a -> unit) -> 'a provider
  val run : 'a provider -> ('a -> 'b) -> ('b,error) result

  (** Return the startup/use result and the first ordinary release failure's
      provider name separately. Exceptions and cancellation still propagate. *)
  val run_detailed : 'a provider -> ('a -> 'b) -> ('b,error) result * string option

  module Graph : Graph with type switch = Switch.t and type 'a provider = 'a provider
end
