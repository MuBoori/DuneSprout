(** Typed argument templates (outbound-02; spec 2.2 and N10). A template's type
    is the function a caller applies, so there is no argv list to supply.
    Constructors never fail: an invalid template is refused by
    [Program.declare], and an invalid value by [Program.admit].

    A template is not opaque: it can be compared and hashed. It holds only
    declared constants and must not hold a secret. *)

type text_class =
  | Word  (** ASCII letters, digits, [_], [-] and [.], not starting with [.] *)
  | Line
      (** valid UTF-8 without [/ \ @ = : ~ |] and their dot and slash look-alikes, not starting with [.] or [+] *)
  | Unrestricted_line
      (** valid UTF-8. The value may name a file or a URL: review the program's grammar *)

type 'a value
val int : min:int -> max:int -> int value
val choice : ('a * string) list -> 'a value
val text : text_class -> max_bytes:int -> string value

type ('f, 'r) t
val empty : ('r, 'r) t
val literal : string -> ('f, 'r) t -> ('f, 'r) t
val flag : string -> ('f, 'r) t -> (bool -> 'f, 'r) t
val option : string -> 'a value -> ('f, 'r) t -> ('a -> 'f, 'r) t
val option_pair : string -> 'a value -> ('f, 'r) t -> ('a -> 'f, 'r) t
val positional : 'a value -> ('f, 'r) t -> ('a -> 'f, 'r) t
val terminator : ('f, 'r) t -> ('f, 'r) t

(** The caps of the whole argv, argv[0] included: 64 elements, and 64 KiB
    without the ending NULs. *)

val argv_elements : int
val argv_bytes : int

(** Valid UTF-8 without control and invisible characters: C0, C1, DEL, U+2028,
    U+2029, bidirectional controls, U+200B, U+2060 to U+2064, U+FEFF, tag
    characters and noncharacters. U+200C and U+200D are accepted. May be
    empty. *)
val plain : string -> bool

(** Whether the template keeps every declaration rule. The element cap counts
    every flag as present, so no accepted template can exceed it at a call. The
    byte cap applies here to the constants, a declared argv[0] included. *)
val valid : argv0:string option -> ('f, 'r) t -> bool

(** What a template declares, in argv order, for discovery ([Manifest]). The text
    of a literal or of a choice can name a path, so none is handed out. *)

type value_shape =
  | Integer of { min : int; max : int }
  | One_of of int  (** the number of its values *)
  | Text_of of { text_class : text_class; max_bytes : int }
type element =
  | Constant                          (** a literal *)
  | Switch of string                  (** a flag *)
  | Assigned of string * value_shape  (** [--name=value] *)
  | Pair of string * value_shape      (** the name, then the value *)
  | Operand of value_shape
  | End_of_options
val shape : ('f, 'r) t -> element list

(** A value that polymorphic comparison and hashing see only as the identity of
    an object. *)
type 'a hidden = < value : 'a >

val hide : 'a -> 'a hidden

(** [apply template finish] is the function of the template's values. It ends
    in [finish (Some arguments)], argv without argv[0], or in [finish None]
    when a value was refused. Before that it is a closure that holds the values
    given so far only in a [hidden] one; what [finish] holds is its caller's. *)
val apply : ('f, 'r) t -> (string list option -> 'r) -> 'f
