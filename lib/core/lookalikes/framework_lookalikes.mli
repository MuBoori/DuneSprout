(** Characters that NFKC or Windows best-fit conversion maps to [.], [..],
    [...], [/] or [\\], refused wherever a value must not turn into a path
    (outbound-01 E5, outbound-02 Amendment 2). *)

(** U+2024, U+2025, U+2026, U+FE52, U+FF0E, U+2215, U+2044, U+FF0F, U+29F5,
    U+FE68, U+FF3C, and the presentation forms U+FE30 (two-dot leader) and
    U+FE19 (vertical ellipsis). *)
val code_points : int list

(** The same characters in UTF-8. In valid UTF-8 a byte match is a character match. *)
val utf8 : string list
