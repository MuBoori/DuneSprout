(** Contextual checks after a pure form or JSON schema. *)

type code = Invalid | Ineligible | Conflict
(** The path runs from the root to the leaf named by [field]. *)
type issue = private { field : string; code : code; path : Structured_json.segment list }

val code_name : code -> string
(** Stable public code for presentation and localization. *)

type ('input_error, 'failure) error =
  | Invalid_input of 'input_error
  | Invalid_domain of issue
  | Check_failed of 'failure

type ('context, 'input, 'output, 'failure) t

(** Declare a domain check on one field. Its name uses 1–64 ASCII lowercase
    letters, digits or underscores, starting with a letter. The callback may
    suspend on the calling fiber. [Ok None] rejects the field with [code].
    [Error] carries an application-specific check failure. Exceptions and
    cancellation propagate through this API. *)
val on_field : field:string -> code:code ->
  (context:'context -> 'input -> ('output option, 'failure) result) ->
  ('context, 'input, 'output, 'failure) t

(** Declare a rule on a path of one to sixteen object field names. Each name
    follows [on_field]'s grammar. Binding checks declarations independently
    of the incoming value. The typed callback handles missing optional or
    nullable values as required by its domain rule. *)
val on_json_path : path:string list -> code:code ->
  (context:'context -> 'input -> ('output option, 'failure) result) ->
  ('context, 'input, 'output, 'failure) t

(** Run the second check only after the first succeeds, using its typed output.
    Composition raises [Invalid_argument] above 256 registered checks. Each
    occurrence counts, including checks from a reused subchain. *)
val then_ :
  ('context, 'input, 'intermediate, 'failure) t ->
  ('context, 'intermediate, 'output, 'failure) t ->
  ('context, 'input, 'output, 'failure) t

(** Bind authored checks to a form schema. Invalid field declarations raise
    [Invalid_argument] at binding. Each invocation fully decodes the input
    and applies the schema's pure refinements before running any check. *)
val for_form : 'input Validation.t -> ('context, 'input, 'output, 'failure) t ->
  context:'context -> (string * string) list -> ('output, (Validation.error list, 'failure) error) result

(** Bind authored checks to explicitly declared JSON object paths. An array,
    tagged variant, or dictionary can be named as a field, and traversal
    stops at that field. Limits and decoding use [Structured_json]. *)
val for_json : ?limits:Structured_json.limits -> 'input Structured_json.fields ->
  ('context, 'input, 'output, 'failure) t ->
  context:'context -> string -> ('output, (Structured_json.error, 'failure) error) result

(** Bind a root JSON array of objects to the declared item checks. Decode
    every item before any domain callback. Check items in input order and
    stop at the first rejection, prepending its zero-based index to the path.
    An optional total-order comparator rejects repeated items before domain
    checks. The maximum item count times the number of checks must be at most 256. *)
val for_json_array : ?limits:Structured_json.limits -> ?min_items:int ->
  ?distinct:('input -> 'input -> int) -> max_items:int ->
  'input Structured_json.fields -> ('context, 'input, 'output, 'failure) t ->
  context:'context -> string -> ('output list, (Structured_json.error, 'failure) error) result
