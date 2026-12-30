type t = Framework_storage_internal.t
type error = Framework_storage_internal.error =
  Invalid_key | Invalid_limit | Invalid_chunk | Closed | Busy | Not_found
  | Forbidden | Too_large | Exists | Unavailable | Commit_unknown
module Key = Framework_storage_internal.Key
let read = Framework_storage_internal.read
let create = Framework_storage_internal.create
let create_stream = Framework_storage_internal.create_stream
