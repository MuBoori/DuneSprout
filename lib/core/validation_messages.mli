(** Authored messages for stable validation codes and field paths. *)
type code = Invalid_choice | Domain of Domain_validation.code
type key
type locale
type catalog
type selection
type document

(** One to 16 declared object field names. Names are 1–64 lowercase letters,
    digits or underscores, beginning with a letter. *)
val key : path:string list -> code:code -> key option

(** Array item errors retain their index in the response pointer. Message
    lookup uses the authored field path relative to the item. *)
val of_domain : Domain_validation.issue -> key

(** Parse a bounded ASCII language tag and normalize it to lowercase. *)
val locale : string -> locale option
val locale_name : locale -> string

(** One to eight locales, including [fallback], with the same one to 64
    distinct keys in each locale. Messages are authored UTF-8 lines of at most
    160 bytes, suitable for typed form controls. *)
val catalog : fallback:locale -> (locale * (key * string) list) list -> catalog option

(** Select by descending quality and input order for tied qualities. A tag can
    match a declared parent tag. Missing, unsupported or unusable language
    preferences select the authored fallback. Only headers of at most 256
    bytes and sixteen ranges participate. *)
val select : catalog -> accept_language:string option -> selection
val selected_language : selection -> string
val message : selection -> key -> string option

(** Project one to 16 declared issues to a bounded JSON:API errors document.
    Contains the typed code, localized detail and JSON Pointer. *)
val json : selection -> key list -> document option
val body : document -> string
val language : document -> string
