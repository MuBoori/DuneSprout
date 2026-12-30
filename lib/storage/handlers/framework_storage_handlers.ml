module Http = Framework_http.Http

let route endpoint ~scope handler =
  Http.route endpoint (fun guard input ->
    match scope guard with
    | None -> Http.text ~status:503 "Service unavailable"
    | Some provider ->
        Framework_storage_bootstrap.with_caller provider (fun caller -> handler caller guard input))

let bind_job job ~scope handler =
  Queue_bootstrap.bind job (fun context payload ->
    match scope payload with
    | None -> Queue_bootstrap.Reject
    | Some provider ->
        Framework_storage_bootstrap.with_caller provider (fun caller -> handler caller context payload))

let create_upload caller key upload =
  let content = Framework_core.Multipart.content upload in
  let offset = ref 0 in
  Framework_storage.create_stream caller key (fun () ->
    let remaining = String.length content - !offset in
    if remaining = 0 then Ok None else
    let length = min remaining 4096 in
    let chunk = String.sub content !offset length in
    offset := !offset + length;
    Ok (Some chunk))
