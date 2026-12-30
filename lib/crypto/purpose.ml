type 'p t = string

let lower = function 'a'..'z' -> true | _ -> false

let valid_char = function
  | 'a'..'z' | '0'..'9' | '.' | '_' | '-' -> true
  | _ -> false

type 'p purpose = 'p t

module Make (Name : sig val name : string end) () = struct
  type t
  let value =
    let name = Name.name in
    let length = String.length name in
    if length = 0 || length > 64 || not (lower name.[0] && String.for_all valid_char name)
    then invalid_arg "Invalid cryptographic purpose";
    name
end

let name purpose = purpose
