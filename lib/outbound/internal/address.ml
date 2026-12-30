type category = Loopback | Private | Link_local | Cgnat | Metadata | Multicast | Reserved | Unspecified
  | Documentation | Benchmarking | Unique_local | Outside_declared_range

let category_label = function
  | Loopback -> "loopback" | Private -> "private" | Link_local -> "link_local" | Cgnat -> "cgnat"
  | Metadata -> "metadata" | Multicast -> "multicast" | Reserved -> "reserved" | Unspecified -> "unspecified"
  | Documentation -> "documentation" | Benchmarking -> "benchmarking" | Unique_local -> "unique_local"
  | Outside_declared_range -> "outside_declared_range"

let byte s i = Char.code s.[i]
let zeros n = String.make n '\000'

(* Cloud metadata addresses (spec Amendment 2 and its controller
   clarification): 169.254.169.254 and Alibaba Cloud's 100.100.100.200 (inside
   CGNAT). fd00:ec2::254 is checked in [v6]. *)
let v4 raw =
  let a = byte raw 0 and b = byte raw 1 and c = byte raw 2 and d = byte raw 3 in
  if (a = 169 && b = 254 && c = 169 && d = 254) || (a = 100 && b = 100 && c = 100 && d = 200) then Some Metadata
  else if a = 0 then Some Unspecified
  else if a = 127 then Some Loopback
  else if a = 10 || (a = 172 && b land 0xf0 = 16) || (a = 192 && b = 168) then Some Private
  else if a = 169 && b = 254 then Some Link_local
  else if a = 100 && b land 0xc0 = 64 then Some Cgnat
  else if (a = 192 && b = 0 && c = 2) || (a = 198 && b = 51 && c = 100) || (a = 203 && b = 0 && c = 113)
  then Some Documentation
  else if a = 198 && b land 0xfe = 18 then Some Benchmarking
  else if a >= 224 && a <= 239 then Some Multicast
  else if a >= 240 then Some Reserved
  else if (a = 192 && b = 0 && c = 0) || (a = 192 && b = 88 && c = 99) then Some Reserved
  else None

let pick raw offsets = String.init 4 (fun k -> raw.[List.nth offsets k])

(* RFC 6052 layouts of an IPv4 address under a local-use NAT64 prefix inside
   64:ff9b:1::/48 (RFC 8215): the prefix may be /48, /56, /64 or /96, and byte 8
   (bits 64-71) is always skipped. *)
let local_nat64_layouts = [ [6; 7; 9; 10]; [7; 9; 10; 11]; [9; 10; 11; 12]; [12; 13; 14; 15] ]

let is_local_nat64 raw = String.sub raw 0 6 = "\x00\x64\xff\x9b\x00\x01"

(* The IPv4 address embedded in a 16-byte address, for the IPv4-embedding
   prefixes that internal ranges may not overlap (Endpoint.declare): IPv4-mapped
   ::ffff:0:0/96, SIIT ::ffff:0:0:0/96, NAT64 64:ff9b::/96, IPv4-compatible
   ::/96 (except :: and ::1, which are IPv6 unspecified and loopback), local-use
   NAT64 64:ff9b:1::/48 in the /48 layout, and 6to4 2002::/16. *)
let embedded_v4 raw =
  if String.length raw <> 16 then None
  else if String.sub raw 0 12 = zeros 10 ^ "\xff\xff"
       || String.sub raw 0 12 = zeros 8 ^ "\xff\xff\x00\x00"
       || String.sub raw 0 12 = "\x00\x64\xff\x9b" ^ zeros 8
  then Some (String.sub raw 12 4)
  else if String.sub raw 0 12 = zeros 12 then
    if raw = zeros 16 || raw = zeros 15 ^ "\001" then None else Some (String.sub raw 12 4)
  else if is_local_nat64 raw then Some (pick raw (List.hd local_nat64_layouts))
  else if byte raw 0 = 0x20 && byte raw 1 = 0x02 then Some (String.sub raw 2 4)
  else None

let v6 raw =
  let w i = byte raw (2 * i) * 256 + byte raw (2 * i + 1) in
  let embedded offset = v4 (String.sub raw offset 4) in
  (* Forms that are refused whatever they embed are still reported as
     metadata when they embed a metadata IPv4 address. *)
  let reserved_unless_metadata offset = if embedded offset = Some Metadata then Some Metadata else Some Reserved in
  if raw = "\xfd\x00\x0e\xc2" ^ zeros 10 ^ "\x02\x54" then Some Metadata
  else if raw = zeros 16 then Some Unspecified
  else if raw = zeros 15 ^ "\001" then Some Loopback
  else if String.sub raw 0 12 = zeros 10 ^ "\xff\xff" then embedded 12          (* ::ffff:0:0/96 *)
  else if String.sub raw 0 12 = "\x00\x64\xff\x9b" ^ zeros 8 then embedded 12   (* 64:ff9b::/96 *)
  else if w 0 = 0x2002 then                                                     (* 2002::/16 *)
    (* 6to4 is deprecated (RFC 7526) and refused whatever it embeds; a refused
       embedded IPv4 keeps its more specific category. *)
    (match embedded 2 with Some c -> Some c | None -> Some Reserved)
  else if String.sub raw 0 12 = zeros 12 then reserved_unless_metadata 12      (* ::/96 compatible *)
  else if String.sub raw 0 12 = zeros 8 ^ "\xff\xff\x00\x00" then reserved_unless_metadata 12 (* SIIT *)
  else if w 0 land 0xfe00 = 0xfc00 then Some Unique_local
  else if w 0 land 0xffc0 = 0xfe80 then Some Link_local
  else if w 0 land 0xffc0 = 0xfec0 then Some Reserved
  else if byte raw 0 = 0xff then Some Multicast
  else if w 0 = 0x2001 && w 1 = 0x0db8 then Some Documentation
  else if w 0 = 0x3fff && w 1 land 0xf000 = 0 then Some Documentation         (* 3fff::/20, RFC 9637 *)
  (* The rest of 3ff0::/12 is refused too: the returned 6bone 3ffe::/16
     (RFC 3701) and space IANA never allocated. Deliberately stricter than
     the /20 documentation prefix. *)
  else if w 0 land 0xfff0 = 0x3ff0 then Some Reserved
  else if w 0 = 0x2001 && w 1 = 0x0002 && w 2 = 0 then Some Benchmarking       (* 2001:2::/48 *)
  else if is_local_nat64 raw then                                              (* 64:ff9b:1::/48 *)
    if List.exists (fun layout -> v4 (pick raw layout) = Some Metadata) local_nat64_layouts then Some Metadata
    else Some Reserved
  else if w 0 = 0x0100 && w 1 = 0 && w 2 = 0 && w 3 = 0 then Some Reserved     (* 100::/64 *)
  else if w 0 = 0x2001 && w 1 < 0x0200 then Some Reserved                      (* 2001::/23 *)
  else if w 0 land 0xe000 <> 0x2000 then Some Reserved                         (* outside 2000::/3 *)
  else None

let classify_external raw =
  match String.length raw with 4 -> v4 raw | 16 -> v6 raw | _ -> Some Reserved

(* For an internal endpoint, an IPv4-embedded answer stands for its embedded
   IPv4 address: it is checked against the declared IPv4 ranges, and that
   4-byte address is the one returned for dialling, so the connection goes over
   IPv4 to exactly the address that was checked (never through a translator).
   Declaration refuses IPv6 ranges that overlap an embedding prefix, so no IPv6
   range can admit these forms. *)
let dialled raw = match embedded_v4 raw with Some v4 -> v4 | None -> raw

let admit endpoint_class = function
  | [] -> invalid_arg "Address.admit"
  | first :: _ as all ->
      match endpoint_class with
      | Endpoint.External ->
          (match List.find_map classify_external all with Some c -> Error c | None -> Ok first)
      | Endpoint.Internal ranges ->
          let refuse raw =
            (* Spec Amendment 2: a metadata address is refused even inside a
               declared range. [classify_external] reports every embedded form
               of a metadata IPv4 address (each one [dialled] unwraps) as
               Metadata. *)
            if classify_external raw = Some Metadata then Some Metadata
            (* Fix round 4: an IPv4 address in 0.0.0.0/8, plain or unwrapped
               (e.g. local-use NAT64 64:ff9b:1::a00:1 read in the /48 layout
               as 0.0.0.0), reaches the local host when dialled: refused
               whatever ranges are given. *)
            else if String.length (dialled raw) = 4 && byte (dialled raw) 0 = 0 then Some Unspecified
            else if List.exists (fun r -> Endpoint.contains r (dialled raw)) ranges then None
            else Some Outside_declared_range in
          (match List.find_map refuse all with Some c -> Error c | None -> Ok (dialled first))

(* E7: the one canonical text of an address, exactly what inet_ntop (glibc
   and the BSD libc) gives for these bytes and the only form the native helper
   accepts: dotted decimal for IPv4; for IPv6 lower-case hex without leading
   zeros, the leftmost longest run of two or more zero groups written "::"
   (RFC 5952), and the mixed forms ::ffff:a.b.c.d (mapped) and ::a.b.c.d (the
   first six groups zero, the seventh not). *)
let to_text raw =
  let dotted off = String.concat "." (List.init 4 (fun i -> string_of_int (byte raw (off + i)))) in
  if String.length raw = 4 then dotted 0
  else
    let word i = byte raw (2 * i) * 256 + byte raw (2 * i + 1) in
    let rec scan i (best_start, best_len) =
      if i >= 8 then (best_start, best_len)
      else if word i <> 0 then scan (i + 1) (best_start, best_len)
      else
        let rec stop j = if j < 8 && word j = 0 then stop (j + 1) else j in
        let j = stop i in
        scan j (if j - i > best_len then (i, j - i) else (best_start, best_len)) in
    let groups a b = String.concat ":" (List.init (b - a) (fun k -> Printf.sprintf "%x" (word (a + k)))) in
    match scan 0 (0, 0) with
    | 0, 6 -> "::" ^ dotted 12
    | 0, 5 when word 5 = 0xffff -> "::ffff:" ^ dotted 12
    | start, len when len >= 2 -> groups 0 start ^ "::" ^ groups (start + len) 8
    | _ -> groups 0 8
