type error = { rule:string; path:string }

(** A verified library member: its unit name, its interface CRC and the
    interfaces (names and CRCs) its bytecode object was compiled against,
    which its native object's interface imports equal. *)
type member = { unit:string; crc:Digest.BLAKE128.t; imports:(string * Digest.BLAKE128.t option) list }

(** Verify both archives and their object members against the exact reviewed
    list of compiled units in this Dune library directory. Return the
    interface checksums used by the typed annotation verifier. *)
val verify : directory:string -> library:string -> units:string list ->
  ((string * Digest.BLAKE128.t) list,error) result

(** As [verify], returning each member with its bytecode interface imports.
    Also requires the native object directory to hold exactly each member's
    [.cmx] and [.o] (plus, optionally, the native [.cmt] Dune leaves behind),
    and each member's native imports to match its bytecode imports. *)
val members : directory:string -> library:string -> units:string list ->
  (member list,error) result
