(* outbound-02 Task 8: the first part of lazy_probe.ml, which is run_probe.ml
   with its own copy of the run engine (see dune). With io_uring a cancelled wait
   for a descriptor ends only when Eio next handles what the kernel has completed,
   and so not while a timer is always due (spec, Amendment 9). Here the waits do
   the same on every system: a cancelled one ends when Eio next looks at its
   descriptors. *)
let ready = snd (Unix.pipe ~cloexec:true ())

module Eio_unix = struct
  include Eio_unix
  let ends_late wait fd = try wait fd with Eio.Cancel.Cancelled _ as cancelled ->
    Eio.Cancel.protect (fun () -> Eio_unix.await_writable ready);
    raise cancelled
  let await_readable fd = ends_late Eio_unix.await_readable fd
  let await_writable fd = ends_late Eio_unix.await_writable fd
end
