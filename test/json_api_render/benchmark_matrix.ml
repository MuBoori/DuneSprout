module J = Framework_core.Json_api
let ok = Result.get_ok
type row = { id : string; name : string; value : int64 }
let base = ok (J.resource ~type_:"items" ~id:(fun row -> row.id) [
 J.attribute "name" (fun row -> J.String row.name);
 J.attribute "active" (fun _ -> J.Bool true);
 J.attribute "value" (fun row -> J.Int row.value)])
let related = ok (J.resource ~type_:"items" ~id:(fun row -> row.id) [
 J.attribute "name" (fun row -> J.String row.name);
 J.relationship "owner" ~type_:"people" (fun _ -> J.Present "owner");
 J.relationship_to_many "tags" ~type_:"tags" (fun _ -> J.Many ["a";"b";"c"])])
let badge = ok (J.resource ~type_:"badges" ~id:(fun _ -> "badge") [J.attribute "name" (fun r -> J.String r.name)])
let owner = ok (J.resource ~type_:"people" ~id:(fun _ -> "owner") [
 J.attribute "name" (fun r -> J.String r.name);
 J.include_to_one "badge" badge (fun r -> J.Loaded r)])
let included = ok (J.resource ~type_:"items" ~id:(fun r -> r.id) ~nested_includes:["owner.badge"] [
 J.attribute "name" (fun r -> J.String r.name);
 J.include_to_one "owner" owner (fun r -> J.Loaded r)])
let sparse = ok (J.fieldset base ["name"])
let rows count name = List.init count (fun i ->
 let n=i+1 in {id=string_of_int n;name=name n;value=Int64.of_int n})
let cases = [
 "empty", base, None, [];
 "small", base, None, rows 1 (fun _ -> "item");
 "ascii", base, None, rows 16 (fun n -> "item " ^ string_of_int n);
 "unicode", base, None, rows 16 (fun _ -> "مرحبا λ 😀 café 日本語");
 "escapes", base, None, rows 16 (fun _ -> String.init 128 (fun i -> Char.chr (i mod 32)));
 "sparse", base, Some sparse, rows 16 (fun _ -> "item");
 "relations", related, None, rows 16 (fun _ -> "item");
 "included", included, None, rows 16 (fun _ -> "item");
 "nested", included, None, rows 16 (fun _ -> "item");
 "near_limit", base, None, rows 60 (fun _ -> String.make 4096 'x')]
let () =
 let dump = Array.length Sys.argv = 3 && Sys.argv.(2) = "--dump" in
 let name,iterations = match Array.to_list Sys.argv with
 | [_;name;"--dump"] -> name,1
 | [_;name;n] -> name,int_of_string n | _ -> invalid_arg "benchmark_matrix CASE ITERATIONS" in
 if iterations < 1 || iterations > 1_000_000 then invalid_arg "iterations";
 let _,resource,fields,rows =
  if String.starts_with ~prefix:"literal-" name then (
   let length=int_of_string (String.sub name 8 (String.length name-8)) in
   if length<0 || length>4096 then invalid_arg "string length";
   name,base,None,rows 16 (fun _ -> String.make length 'x')
  ) else List.find (fun (n,_,_,_) -> name=n) cases in
 let include_ = match name with
 | "included" -> Some (ok (J.includes resource ["owner"]))
 | "nested" -> Some (ok (J.includes resource ["owner.badge"]))
 | _ -> None in
 let document () = J.body (ok (J.collection ?fields ?include_ resource rows)) in
 let first = document () in
 if dump then (print_string first; exit 0);
 let run count =
  let bytes=ref 0 in for _=1 to count do bytes:= !bytes + String.length (document ()) done; !bytes in
 let warmup = min 5000 iterations in
 let warmup_bytes = run warmup in
 if warmup_bytes <> warmup * String.length first then failwith "warmup byte count";
 Gc.full_major ();
 let allocated = Gc.allocated_bytes () and cpu = Sys.time () in
 let wall=Mtime_clock.counter () in
 let bytes = run iterations in
 let wall=Mtime.Span.to_float_ns (Mtime_clock.count wall) in
 let cpu=Sys.time () -. cpu and allocated=Gc.allocated_bytes () -. allocated in
 if bytes <> iterations * String.length first then failwith "measured byte count";
 if document () <> first then failwith "output changed";
 Printf.printf "{\"case\":\"%s\",\"iterations\":%d,\"bytes\":%d,\"digest\":\"%s\",\"cpu_ns\":%.3f,\"wall_ns\":%.3f,\"allocated_bytes\":%.3f}\n"
  name iterations (String.length first) (Digest.to_hex (Digest.string first))
  (cpu *. 1e9 /. float iterations) (wall /. float iterations) (allocated /. float iterations)
