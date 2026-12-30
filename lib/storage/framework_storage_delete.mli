(** Separately injected authority to remove an object by key. *)
type t = Framework_storage_internal.deletion

(** Remove the object at this key and synchronize the parent directory.
    [Not_found] means the key was absent. [Commit_unknown] means that the
    object was removed, or may have been, and that nobody confirmed it as
    durable. A fresh read shows what is visible, not what is durable. *)
val remove : t -> Framework_storage.Key.t -> (unit,Framework_storage.error) result
