(** A completed outbound response (outbound-01). Header names are lower case;
    headers and body are untrusted data from the peer. [profile] is the
    helper's fixed record of the qualified TLS profile the connection used.
    [attempts] counts the attempts of the final hop and [redirects] the hops
    followed. *)
type t = { status : int; headers : (string * string) list; body : string;
           profile : Status_record.profile; attempts : int; redirects : int }
