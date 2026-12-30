(** Immutable application translation catalogs. *)
type locale

(** Two to eight ASCII letters followed by optional dash-separated
    one-to-eight-character alphanumeric subtags. At most 35 bytes, normalized
    to lowercase. *)
val locale : string -> locale option

(** A proleptic Gregorian civil date. Years range from 1 through 9999. *)
type date
val date : year:int -> month:int -> day:int -> date option

type _ parameters =
  | End : unit parameters
  | Text : string * 'rest parameters -> (string * 'rest) parameters
  | Integer : string * 'rest parameters -> (int * 'rest) parameters
  | Date : string * 'rest parameters -> (date * 'rest) parameters

type 'a message
type 'a cardinal
type category = Zero | One | Two | Few | Many | Other
type entry
type catalog
type rendered

(** Declare up to 16 distinct named parameters. Keys contain dot-separated
    identifiers and occupy at most 64 bytes. Identifiers start with a lowercase
    ASCII letter and continue with lowercase letters, digits or underscores. *)
val message : key:string -> 'a parameters -> 'a message option

val entry : 'a message -> (locale * string) list -> entry

(** Declare a signed integer count and up to 15 additional distinct named
    parameters. Each plural form may mention or omit the named count. *)
val cardinal : key:string -> count:string -> 'a parameters -> 'a cardinal option

(** Authored locales whose primary language is [en] require exactly [One] and
    [Other]. [ar] requires all six categories. All other primary languages
    are refused for cardinal entries. *)
val cardinal_entry : 'a cardinal -> (locale * (category * string) list) list -> entry

(** Validate up to 64 distinct messages with up to eight translations each.
    Every message requires the exact fallback locale. Templates are nonempty
    UTF-8 lines of up to 512 bytes. [{name}] substitutes a declared parameter;
    [{{] and [}}] produce literal braces. Every declared parameter must occur,
    except the implicit count in a cardinal form. [{name,number}] groups an
    integer using the authored locale (en, en-US, de, de-DE, ar or ar-EG).
    A [Date] placeholder uses the Gregorian numeric year/month/day pattern
    for those same locales. Each template can contain at most 32 substitutions. *)
val catalog : fallback:locale -> entry list -> catalog option

(** Resolve an explicit locale against this message's exact and parent
    translations, then its configured fallback. Values must match the
    declaration's type. Text arguments are UTF-8 lines of at most 256 bytes
    and may be empty. Plain integer placeholders use ungrouped signed decimal.
    Substitute literally, with a 4,096-byte output limit. Returns [None] for an
    unregistered declaration, invalid text or output overflow. *)
val render : catalog -> locale:locale -> 'a message -> 'a -> rendered option

(** Select the message's actual translation language before applying its
    Unicode CLDR 49 cardinal rule. Category calculation uses the count's
    magnitude, including [min_int]. An interpolated count retains its sign. *)
val render_cardinal : catalog -> locale:locale -> 'a cardinal -> count:int -> 'a -> rendered option

type preferences = Language_preferences.t

(** Parse the request header once for reuse across messages. *)
val preferences : string option -> preferences

(** Resolve a bounded Accept-Language header against this declaration's
    translations. Higher quality wins, and input order breaks ties. Each
    positive range tries its exact tag and parents. A wildcard selects an unnamed alternative, preferring the
    catalog fallback. Named zero qualities exclude matching candidates. Missing, oversized or unmatched preferences fall back.
    At most 256 bytes and 16 ranges participate. *)
val render_preferred : catalog -> preferences:preferences -> 'a message -> 'a -> rendered option

(** Apply the same preference selection before choosing the cardinal form. *)
val render_cardinal_preferred : catalog -> preferences:preferences -> 'a cardinal ->
  count:int -> 'a -> rendered option

(** Resolve two registered plain messages to the same authored locale. Try
    their common exact or closest parent locale, then the catalog fallback.
    Render each message with its own typed arguments and the usual bounds. *)
val render_pair : catalog -> locale:locale -> ('a message * 'a) -> ('b message * 'b) ->
  (rendered * rendered) option

val language : rendered -> string

(** Plain text. Use the escape-aware text constructor at the rendering surface. *)
val text : rendered -> string
