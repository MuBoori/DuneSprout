let stop = "\000"

let encode (launch : Installation.launch) (declared : Program.declaration) argv =
  let limits = declared.limits in
  let environment = List.map (fun (name, value) -> name ^ "=" ^ value) declared.environment in
  let address_mib = match launch.containment with
    | Installation.Tree -> limits.address_space / (1024 * 1024)
    | Installation.Group -> 0 in
  let body = Buffer.create 4096 in
  let number n = Buffer.add_int32_be body (Int32.of_int n) in
  let text s = number (String.length s); Buffer.add_string body s in
  List.iter number [declared.timeouts.total_ms; limits.cpu_seconds; limits.file_bytes; limits.open_files; address_mib;
                    List.length argv; List.length environment];
  List.iter text (launch.path :: argv @ environment);
  (* The magic, the version and the length of the whole frame. *)
  let head = Buffer.create 12 in
  Buffer.add_string head "FWPG";
  Buffer.add_int32_be head 1l;
  Buffer.add_int32_be head (Int32.of_int (12 + Buffer.length body));
  Buffer.contents head ^ Buffer.contents body
