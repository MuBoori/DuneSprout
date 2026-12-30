type error = Invalid_key | Invalid_limit | Invalid_chunk | Closed | Busy | Not_found
           | Forbidden | Too_large | Exists | Unavailable | Commit_unknown

let max_depth = 8

module Key = struct
  type t = string list

  let valid_head = function 'a'..'z' | '0'..'9' -> true | _ -> false
  let valid_segment segment =
    let size = String.length segment in
    size >= 1 && size <= 63 && valid_head segment.[0] &&
    String.for_all (fun char -> valid_head char || char = '_' || char = '-' || char = '.') segment

  let of_string value =
    if String.length value > max_depth * 64 - 1 then Error Invalid_key else
    let segments = String.split_on_char '/' value in
    if List.compare_length_with segments max_depth > 0 || not (List.for_all valid_segment segments)
    then Error Invalid_key
    else Ok segments
  let segments key = key
end

type t = {
  read : Key.t -> (string,error) result;
  create : Key.t -> string -> (unit,error) result;
  create_stream : Key.t -> (unit -> (string option,error) result) -> (unit,error) result;
}

let make ~read ~create ~create_stream = {read;create;create_stream}
let read store = store.read
let create store = store.create
let create_stream store = store.create_stream

type deletion = Key.t -> (unit,error) result
let make_deletion remove = remove
let remove deletion key = deletion key
