(** Strict bounded HTTP/1.1 response parser (spec S7). Ambiguous framing is
    [Malformed]; limits are [Too_large]; an early end of stream is
    [Truncated]. Response headers and bodies are untrusted data.

    Wire budgets: all heads of a response (every [100 Continue] head and
    the final head) share one [max_head] budget, and all chunk metadata of
    a chunked body (chunk-size lines with extensions, the CRLF after each
    chunk's data, trailer lines and the final CRLF) share a second budget
    of [max_head] plus the body bytes received so far; exceeding either is
    [Too_large]. The wire bytes of a chunked body therefore stay within
    [2 * max_body + max_head]; a body split into many tiny chunks beyond
    that is refused. A chunk-size line is capped at 1024 bytes and a
    trailer line at [max_head]. A source that
    returns a negative count or more than it was offered makes [read]
    [Malformed]. Eio's [Flow.single_read] raises [End_of_file] instead of
    returning 0, so an Eio adapter must translate it to 0. *)
type limits = { max_head : int; max_headers : int; max_body : int }
type response = { status : int; headers : (string * string) list; body : string }
type error = Malformed | Too_large | Truncated
type source = bytes -> int -> int -> int          (* 0 at end of stream; 0..len; may raise *)
type pending
val read : limits -> head_request:bool -> source -> (response * pending, error) result
val finish : pending -> [ `End | `Extra ]          (* reads once more: bytes after the end are `Extra *)
