(* The request parser and framing decisions at 364f946, kept as a
   differential reference. Only the test projection combines their results. *)
type error = [ `Bad_request | `Unsupported_version ]

let token_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9'
  | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' | '`' | '|' | '~' -> true
  | _ -> false

let trim_ows value =
  let ows = function ' ' | '\t' -> true | _ -> false in
  let first = ref 0 and last = ref (String.length value) in
  while !first < !last && ows value.[!first] do incr first done;
  while !last > !first && ows value.[!last - 1] do decr last done;
  String.sub value !first (!last - !first)

let header line =
  match String.index_opt line ':' with
  | None | Some 0 -> Error `Bad_request
  | Some split ->
      let name = String.sub line 0 split in
      let value = String.sub line (split + 1) (String.length line - split - 1) in
      if not (String.for_all token_char name) ||
         not (String.for_all (fun c -> c = '\t' || (Char.code c >= 32 && Char.code c <> 127)) value)
      then Error `Bad_request
      else Ok (String.lowercase_ascii name, trim_ows value)

let parse = function
  | [] -> Error `Bad_request
  | request_line :: lines ->
      match String.split_on_char ' ' request_line with
      | [meth; resource; version] when meth <> "" && String.for_all token_char meth &&
          resource <> "" && String.for_all (fun c -> Char.code c > 32 && Char.code c < 127) resource ->
          if version <> "HTTP/1.1" then
            if String.length version = 8 && String.starts_with ~prefix:"HTTP/" version &&
               version.[5] >= '0' && version.[5] <= '9' && version.[6] = '.' &&
               version.[7] >= '0' && version.[7] <= '9'
            then Error `Unsupported_version else Error `Bad_request
          else
            let headers = List.fold_left (fun state line -> Result.bind state (fun headers ->
              Result.map (fun pair -> pair :: headers) (header line))) (Ok []) lines in
            Result.map (fun reversed ->
              let headers = List.rev reversed in
              {
              Cohttp.Request.meth = Cohttp.Code.method_of_string meth;
              resource; version = `HTTP_1_1; headers = Cohttp.Header.of_list headers
              }, headers) headers
      | _ -> Error `Bad_request

type framing = No_body | Fixed of int | Chunked
type rejection = [ error | `Expectation_failed | `Too_large ]
exception Reject of rejection

let framed ~port ~max_body_bytes lines =
  match parse lines with
  | Error reason -> Error (reason :> rejection)
  | Ok (request, fields) ->
      try
        if Cohttp.Request.version request <> `HTTP_1_1 then raise (Reject `Unsupported_version);
        let headers = Cohttp.Request.headers request in
        (match Cohttp.Header.get_multi headers "host" with
         | [host] when host = "127.0.0.1:" ^ string_of_int port ||
             (port = 80 && host = "127.0.0.1") -> ()
         | _ -> raise (Reject `Bad_request));
        if Cohttp.Header.mem headers "expect" then raise (Reject `Expectation_failed);
        let lengths = Cohttp.Header.get_multi headers "content-length" in
        let transfers = Cohttp.Header.get_multi headers "transfer-encoding" in
        (match lengths, transfers with
         | [], [] -> ()
         | [length], [] ->
             if length = "" || not (String.for_all (fun c -> c >= '0' && c <= '9') length)
             then raise (Reject `Bad_request);
             (match int_of_string_opt length with
              | Some length when length <= max_body_bytes -> ()
              | _ -> raise (Reject `Too_large))
         | [], [encoding] when String.lowercase_ascii (String.trim encoding) = "chunked" -> ()
         | _ -> raise (Reject `Bad_request));
        let framing =
          if not (Cohttp.Header.mem headers "content-length" || Cohttp.Header.mem headers "transfer-encoding")
          then No_body
          else match Cohttp.Header.get headers "content-length" with
            | Some length -> Fixed (int_of_string length)
            | None -> Chunked in
        Ok (Cohttp.Code.string_of_method (Cohttp.Request.meth request),
          Cohttp.Request.resource request, fields, framing)
      with Reject reason -> Error reason
