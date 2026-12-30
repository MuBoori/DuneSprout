(* Portable, closed encodings for the framework's typed SQL values. *)
type _ t =
  | Unit : unit t
  | Int : int t
  | Int32 : int32 t
  | Int64 : int64 t
  | Epoch : int64 -> int64 t
  | Bool : bool t
  | Text : int -> string t
  | Jsonb : int -> Jsonb.t t
  | Json_key : Jsonb.key t
  | Mapped : string * 'b t * ('a -> ('b,string) result) * ('b -> ('a,string) result) -> 'a t
  | Option : 'a t -> 'a option t
  | Pair : 'a t * 'b t -> ('a * 'b) t

exception Invalid

let describe shape =
  let nodes = ref 0 in
  let rec visit : type a. a t -> string = fun t ->
    incr nodes;
    if !nodes > 192 then raise Invalid;
    match t with
    | Unit -> "u" | Int -> "i" | Int32 -> "I" | Int64 -> "b" | Epoch _ -> "e" | Bool -> "t"
    | Text bound -> "s" ^ string_of_int bound ^ ";"
    | Jsonb bound -> "j" ^ string_of_int bound ^ ";"
    | Json_key -> "K"
    | Mapped (identity,base,_,_) ->
        "m" ^ string_of_int (String.length identity) ^ ":" ^ identity ^ visit base
    | Option t -> "o" ^ visit t
    | Pair (a,b) -> "p" ^ visit a ^ visit b in
  try Ok (visit shape) with Invalid -> Error Error.Invalid_data

let encode ~limit shape value =
  let out = Buffer.create 64 in
  let reserve n = if n > limit - Buffer.length out then raise Invalid in
  let byte n = reserve 1; Buffer.add_uint8 out n in
  let number n = reserve 8; Buffer.add_int64_be out n in
  let string max x =
    let n = String.length x in
    if n > max || n > 65535 || String.contains x '\000' then raise Invalid;
    reserve (2+n); Buffer.add_uint16_be out n; Buffer.add_string out x in
  let rec write : type a. a t -> a -> unit = fun t x -> match t with
    | Unit -> () | Int -> number (Int64.of_int x) | Int32 -> number (Int64.of_int32 x) | Int64 -> number x
    | Epoch max -> if x < 0L || x > max then raise Invalid else number x
    | Bool -> byte (if x then 1 else 0)
    | Text max -> if String.length x > max || not (String.is_valid_utf_8 x) then raise Invalid else string max x
    | Jsonb max -> string max (Jsonb.to_string x)
    | Json_key -> string Jsonb.key_max_bytes (Jsonb.key_to_string x)
    | Mapped (identity,base,encode,_) ->
        (match encode x with
        | Error _ -> raise Invalid
        | Ok encoded ->
            string (String.length identity) identity;
            write base encoded)
    | Option elem -> (match x with None -> byte 0 | Some v -> byte 1; write elem v)
    | Pair (a,b) -> write a (fst x); write b (snd x) in
  try write shape value; Ok (Buffer.contents out) with Invalid -> Error Error.Invalid_data

let decode ~limit shape wire =
  let pos = ref 0 and length = String.length wire in
  let take n = if n > length - !pos then raise Invalid else let start = !pos in pos := start + n; start in
  let byte () = String.get_uint8 wire (take 1) in
  let number () = String.get_int64_be wire (take 8) in
  let string max =
    let n = String.get_uint16_be wire (take 2) in
    if n > max then raise Invalid;
    let s = String.sub wire (take n) n in
    if String.contains s '\000' then raise Invalid;
    s in
  let validated = function Ok value -> value | Error _ -> raise Invalid in
  let rec read : type a. a t -> a = function
    | Unit -> ()
    | Int -> let v = number () in let n = Int64.to_int v in if Int64.of_int n <> v then raise Invalid else n
    | Int32 ->
        let value = number () in
        let narrow = Int64.to_int32 value in
        if Int64.of_int32 narrow <> value then raise Invalid else narrow
    | Int64 -> number ()
    | Epoch max -> let v = number () in if v < 0L || v > max then raise Invalid else v
    | Bool -> (match byte () with 0 -> false | 1 -> true | _ -> raise Invalid)
    | Text max -> let value = string max in if String.is_valid_utf_8 value then value else raise Invalid
    | Jsonb max -> validated (Jsonb.of_string (string max))
    | Json_key -> validated (Jsonb.key_of_string (string Jsonb.key_max_bytes))
    | Mapped (identity,base,_,decode) ->
        if string (String.length identity) <> identity then raise Invalid;
        validated (decode (read base))
    | Option elem -> (match byte () with 0 -> None | 1 -> Some (read elem) | _ -> raise Invalid)
    | Pair (a,b) -> let left = read a in left, read b in
  try
    if length > limit then raise Invalid;
    let value = read shape in
    if !pos = length then Ok value else Error Error.Invalid_data
  with Invalid -> Error Error.Invalid_data

let rec max_size : type a. a t -> int = function
  | Unit -> 0 | Int | Int32 | Int64 | Epoch _ -> 8 | Bool -> 1 | Text bound | Jsonb bound -> 2 + bound
  | Json_key -> 2 + Jsonb.key_max_bytes
  | Mapped (identity,base,_,_) -> 2 + String.length identity + max_size base
  | Option elem -> 1 + max_size elem | Pair (a,b) -> max_size a + max_size b
