type t = Invalid_config | Unsafe_role | Busy | Timeout | Closed | Concurrent_use
  | Nested_transaction | Rollback_only | Conflict | Not_found | Invalid_data
  | Database | Commit_unknown | Unsupported_version
val code : t -> string
val message : t -> string
