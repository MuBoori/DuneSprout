type t = Framework_cache.Caller.t
type ttl = Framework_cache.ttl
type policy = Framework_cache.Caller.policy
type error = Framework_cache.error =
  Invalid_input | Capacity | Overflow | Corrupt | Configuration | Unavailable | Commit_unknown
type 'a load_error = 'a Framework_cache.Caller.load_error =
  Store of error | Compute of 'a | Wait_timeout | Lease_lost

module Tag = Framework_cache.Tag

module Key = struct
  type 'a t = 'a Framework_cache.Key.t
  let text = Framework_cache.Key.text
  let bool = Framework_cache.Key.bool
  let counter = Framework_cache.Key.counter
end

let ttl_ms = Framework_cache.ttl_ms
let policy = Framework_cache.Caller.policy
let get = Framework_cache.Caller.get
let put = Framework_cache.Caller.put
let add = Framework_cache.Caller.add
let touch = Framework_cache.Caller.touch
let invalidate = Framework_cache.Caller.invalidate
let invalidate_tag = Framework_cache.Caller.invalidate_tag
let increment = Framework_cache.Caller.increment
let get_or_compute = Framework_cache.Caller.get_or_compute

type pending = Framework_cache.After_commit.pending
let defer_invalidate = Framework_cache.After_commit.invalidate

type durable_pending = Framework_cache.Durable.pending
let defer_durable = Framework_cache.Durable.defer
