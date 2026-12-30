type t = Invalid_config | Unsafe_role | Busy | Timeout | Closed | Concurrent_use
  | Nested_transaction | Rollback_only | Conflict | Not_found | Invalid_data
  | Database | Commit_unknown | Unsupported_version
let code = function
  | Invalid_config -> "invalid_configuration"
  | Unsafe_role -> "unsafe_database_role"
  | Busy -> "database_busy"
  | Timeout -> "database_timeout"
  | Closed -> "closed_database_scope"
  | Concurrent_use -> "concurrent_database_use"
  | Nested_transaction -> "nested_transaction"
  | Rollback_only -> "rollback_only"
  | Conflict -> "database_conflict"
  | Not_found -> "not_found"
  | Invalid_data -> "invalid_database_value"
  | Database -> "database_error"
  | Commit_unknown -> "commit_unknown"
  | Unsupported_version -> "unsupported_database_version"

let message = function
  | Invalid_config -> "Invalid database configuration"
  | Unsafe_role -> "Database role has excessive privileges"
  | Busy -> "Database admission limit reached"
  | Timeout -> "Database operation timed out"
  | Closed -> "Database scope is closed or belongs to another domain"
  | Concurrent_use -> "Concurrent session use is not allowed"
  | Nested_transaction -> "Nested transactions are not supported"
  | Rollback_only -> "Transaction cannot commit after a failed operation"
  | Conflict -> "Database constraint conflict"
  | Not_found -> "Database row not found"
  | Invalid_data -> "Database value does not match its declared type or bound"
  | Database -> "Database operation failed"
  | Commit_unknown -> "Commit outcome is unknown; reconcile before retrying"
  | Unsupported_version -> "PostgreSQL version does not meet the framework security baseline"
