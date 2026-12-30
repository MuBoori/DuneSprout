external scan : string -> int -> int = "framework_json_first_escape" [@@noalloc]
let reference text start =
 let length=String.length text in
 if start<0 || start>length then length else
 let rec search i =
  if i=length then length else
  let c=text.[i] in
  if c<' ' || c='"' || c='\\' then i else search (i+1) in
 search start
let check text offset =
 let expected=reference text offset and actual=scan text offset in
 if expected<>actual then failwith (Printf.sprintf "scanner length=%d offset=%d expected=%d actual=%d" (String.length text) offset expected actual)
let lengths = List.init 80 Fun.id @ [127;128;129;255;256;257;4095;4096]
let () =
 List.iter (fun length ->
  let text=Bytes.make length 'a' in
  let positions=if length<80 then List.init length Fun.id else [0;1;15;16;17;length/2;length-1] in
  List.iter (fun position ->
   for byte=0 to 255 do
    Bytes.set text position (Char.chr byte);
    let value=Bytes.to_string text in
    List.iter (check value) [-1;0;position;position+1;length;length+1;min_int;max_int]
   done;
   Bytes.set text position 'a') positions;
  List.iter (check (Bytes.to_string text)) [-1;0;length;length+1;min_int;max_int]) lengths;
 let random=Random.State.make [|2026;12;5;128|] in
 for _=1 to 10000 do
  let n=Random.State.int random 512 in
  let text=String.init n (fun _ -> Char.chr (Random.State.int random 256)) in
  check text (Random.State.int random (n+1))
 done;
 let worker seed () =
  for i=1 to 2000 do
   let length=(i+seed) mod 4097 in
   let text=String.init length (fun j -> if j=(i*17 mod (length+1)) then '"' else 'x') in
   check text 0;
   if i mod 127=0 then Gc.minor ()
  done in
 let domains=List.init 4 (fun seed -> Domain.spawn (worker seed)) in
 for _=1 to 20 do Gc.full_major () done;
 List.iter Domain.join domains;
 print_endline "Native scanner oracle, offsets, byte values, GC and domains passed."
