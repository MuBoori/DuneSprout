"""Negative/positive compilation matrix for the ordinary-code policy checker.

Each row compiles one checked unit (plus optional support units compiled
first in the same directory) with the policy-required warnings, runs the
standalone checker on the checked unit's artifact and compares the verdict.

Rows are data: add a ``Case`` to ``CASES`` with the expected rule, or with
``ACCEPT`` for a positive control. ``--report`` prints every row's observed
verdict without asserting, which is how a RED baseline is recorded.
"""
import dataclasses
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ACCEPT = None
DEFAULT_PACKAGES = ("eio", "cohttp-eio", "tyxml", "caqti-eio", "postgresql")
REPORT = "--report" in sys.argv[1:]
_ARGS = [arg for arg in sys.argv[1:] if arg != "--report"]
CHECKER = str(pathlib.Path(_ARGS[0]).resolve())
INCLUDES = [item for value in _ARGS[1:] for item in ["-I", str(pathlib.Path(value).resolve().parent)]]
sys.argv[1:] = []


@dataclasses.dataclass(frozen=True)
class Case:
    name: str
    source: str
    rule: object  # expected rule name, or ACCEPT
    support: tuple = ()  # ((filename, source), ...) compiled before the checked unit
    unit: str = "fixture"  # checked unit's file stem
    suffix: str = ".ml"  # ".mli" checks the .cmti with --interface
    implementation: object = None  # optional .ml compiled after an .mli
    packages: tuple = DEFAULT_PACKAGES
    flags: tuple = ()
    # When set, one diagnostic must be exactly "<unit><suffix>:<line>: <rule>: <symbol>"
    # (any line when ``line`` is None). Rows that prove one node pin its symbol.
    symbol: object = None
    line: object = None
    # When set, the checked unit's .cmi is replaced after compilation by the
    # .cmi of this interface source, compiled separately (a stale or foreign
    # interface next to the artifact).
    swap_interface: object = None
    # When set, the checker must fail closed with an artifact error matching
    # this regular expression instead of reporting a rule.
    error: object = None
    # Extra checker options, e.g. ("--allow-root", "Fmt").
    checker_args: tuple = ()
    # When set, every diagnostic line must match the expected one (no
    # additional reports such as UID-fallback hits).
    exclusive: bool = False


# A synthetic restricted unit: its name is in the restricted-module list and no
# include directory of this harness provides a real unit with that name.
RESTRICTED_LETOPS = ("flag_engine.ml",
                     "let ( let* ) x f = f x\n"
                     "let ( and* ) a b = (a, b)\n"
                     "let ( let+ ) x f = f x\n")
LETOP_BRIDGE = ("helper.ml", "include Flag_engine\n")
PG = "Postgresql.connection"

CASES = [
    # Classes: every class path form names the restricted owner.
    Case("class-new-exec",
         f'let run () = (new {PG} ~conninfo:"" ())#exec "DROP TABLE x"', "restricted-module"),
    Case("class-inherit",
         f'class evil = object inherit {PG} ~conninfo:"" () end', "restricted-module"),
    Case("class-alias", f"class c = {PG}", "restricted-module"),
    # The nested class alias is the restricted node (line 1). `new M.c` names a
    # local class with a local UID; facade-level class aliases are the surface
    # sweep's responsibility (Task 5).
    Case("class-alias-in-nested-module",
         f'module M = struct class c = {PG} end\nlet f () = new M.c ~conninfo:"" ()',
         "restricted-module", symbol=PG, line=1),
    Case("class-type-inherit",
         f"class type t = object inherit {PG} end", "restricted-module", symbol=PG, line=1),
    Case("class-immediate-object-inherit",
         f'let o () = object inherit {PG} ~conninfo:"" () method extra = 1 end',
         "restricted-module", symbol=PG, line=1),
    Case("class-let-open-restricted",
         "class c = let open Postgresql in object method x = 1 end", "restricted-module",
         symbol="Postgresql", line=1),
    Case("class-type-alias", f"class type t = {PG}", "restricted-module"),
    Case("class-hash-annotation",
         f'let f (c : #{PG}) = c#exec "DROP TABLE x"', "restricted-module"),
    Case("class-constraint",
         f"class c = ({PG} : ?host:string -> ?hostaddr:string -> ?port:string -> "
         "?dbname:string -> ?user:string -> ?password:string -> ?options:string -> "
         "?tty:string -> ?requiressl:string -> ?conninfo:string -> ?startonly:bool -> "
         f"unit -> {PG})", "restricted-module"),
    Case("class-interface-description", f"class c : {PG}", "restricted-module",
         suffix=".mli"),
    Case("class-interface-type-alias", f"class type t = {PG}", "restricted-module",
         suffix=".mli"),
    Case("class-interface-hash-value", f"val f : #{PG} -> unit", "restricted-module",
         suffix=".mli"),
    Case("class-new-through-including-bridge",
         'let f () = (new Bridge.connection ~conninfo:"" ())#exec "x"', "restricted-module",
         support=(("bridge.ml", "include Postgresql\n"),)),
    Case("class-new-through-aliasing-bridge",
         'let f () = (new Bridge.P.connection ~conninfo:"" ())#exec "x"', "restricted-module",
         support=(("bridge.ml", "module P = Postgresql\n"),)),
    Case("class-inherit-through-including-bridge",
         'class evil = object inherit Bridge.connection ~conninfo:"" () end',
         "restricted-module", support=(("bridge.ml", "include Postgresql\n"),)),
    Case("class-hash-through-including-bridge",
         "let f (c : #Bridge.connection) = c#finish", "restricted-module",
         support=(("bridge.ml", "include Postgresql\n"),)),

    # Binding operators: let_ and every and* operator.
    Case("letop-direct-open",
         "open Flag_engine\nlet g x = let* y = x in y", "restricted-module",
         support=(RESTRICTED_LETOPS,), symbol="Flag_engine.let*", line=2),
    Case("letop-direct-qualified",
         "let g x = Flag_engine.(let* y = x in y)", "restricted-module",
         support=(RESTRICTED_LETOPS,), symbol="Flag_engine.let*", line=1),
    Case("letop-bridge-open",
         "open Helper\nlet g x = let* y = x in y", "restricted-module",
         support=(RESTRICTED_LETOPS, LETOP_BRIDGE), symbol="Helper.let*", line=2),
    Case("letop-bridge-local-open",
         "let g x = Helper.(let* y = x in y)", "restricted-module",
         support=(RESTRICTED_LETOPS, LETOP_BRIDGE), symbol="Helper.let*", line=1),
    Case("letop-bridge-let-plus",
         "let g x = Helper.(let+ y = x in y)", "restricted-module",
         support=(RESTRICTED_LETOPS, LETOP_BRIDGE), symbol="Helper.let+", line=1),
    Case("letop-bridge-and-chain",
         "open Helper\nlet g x y z = let* a = x and* b = y and* c = z in (a, b, c)",
         "restricted-module", support=(RESTRICTED_LETOPS, LETOP_BRIDGE), symbol="Helper.and*", line=2),
    Case("letop-bridge-and-only",
         # let* is the user's own; only the and* operators come from the bridge.
         "open Helper\nlet ( let* ) x f = f x\n"
         "let g x y z = let* a = x and* b = y and* c = z in (a, b, c)",
         "restricted-module", support=(RESTRICTED_LETOPS, LETOP_BRIDGE), symbol="Helper.and*", line=3),
    Case("letop-bridge-nested-in-user-letop",
         "module Mine = struct let ( let* ) x f = f x let ( and* ) a b = (a, b) end\n"
         "let g x y z = Mine.(let* a = x and* b = y in Helper.(let* c = (a, b) and* d = z in (c, d)))",
         "restricted-module", support=(RESTRICTED_LETOPS, LETOP_BRIDGE), symbol="Helper.let*", line=2),

    # Syntactic effect handlers name no Effect path.
    Case("effect-handler-match",
         "let abandon (f : unit -> int) = match f () with v -> v | effect _, _k -> 0",
         "effect-handler"),
    Case("effect-handler-match-with-exception",
         "let abandon (f : unit -> int) =\n"
         "  match f () with v -> v | exception Not_found -> 1 | effect _, _k -> 0",
         "effect-handler"),
    Case("effect-handler-try",
         "let abandon (g : unit -> int) = try g () with effect _, _ -> 0", "effect-handler"),
    Case("effect-handler-try-with-exception",
         "let abandon (g : unit -> int) = try g () with Exit -> 1 | effect _, _ -> 0",
         "effect-handler"),
    Case("effect-handler-nested",
         "let outer (g : unit -> int) = let inner () = try g () with effect _, _ -> 0 in inner ()",
         "effect-handler"),

    # Stdlib allowlist (spec amendment 3). Refused modules and units.
    Case("stdlib-callback-register",
         'let () = Callback.register "x" (fun () -> ())', "restricted-module",
         symbol="Stdlib.Callback.register"),
    Case("stdlib-callback-register-exception",
         'exception E\nlet () = Callback.register_exception "e" E', "restricted-module",
         symbol="Stdlib.Callback.register_exception", line=2),
    Case("stdlib-callback-alias",
         "module C = Callback\nlet r = C.register", "restricted-module", symbol="Stdlib__Callback"),
    Case("camlinternal-oo", "let t = CamlinternalOO.create_table [||]", "restricted-module",
         symbol="CamlinternalOO.create_table"),
    Case("camlinternal-oo-alias", "module O = CamlinternalOO", "restricted-module",
         symbol="CamlinternalOO"),
    Case("camlinternal-mod", "let f = CamlinternalMod.init_mod", "restricted-module",
         symbol="CamlinternalMod.init_mod"),
    Case("camlinternal-lazy", "let f = CamlinternalLazy.force_lazy_block", "restricted-module",
         symbol="CamlinternalLazy.force_lazy_block"),
    Case("camlinternal-format", "let f = CamlinternalFormat.make_printf", "restricted-module",
         symbol="CamlinternalFormat.make_printf"),
    Case("effect-deep-try-with",
         "let run (g : unit -> int) =\n"
         "  Effect.Deep.try_with g () { Effect.Deep.effc = (fun _ -> None) }",
         "restricted-module", symbol="Stdlib.Effect.Deep.try_with", line=2),
    Case("effect-shallow", "let f () = Effect.Shallow.fiber (fun () -> ())", "restricted-module",
         symbol="Stdlib.Effect.Shallow.fiber"),
    Case("effect-perform-type",
         "type _ Effect.t += Ask : int Effect.t\nlet ask () = Effect.perform Ask",
         "restricted-module", symbol="Stdlib.Effect.perform", line=2),
    Case("domain-spawn", "let d () = Domain.spawn (fun () -> 1)", "restricted-module",
         symbol="Stdlib.Domain.spawn"),
    Case("domain-dls", "let k = Domain.DLS.new_key (fun () -> 0)", "restricted-module",
         symbol="Stdlib.Domain.DLS.new_key"),
    Case("thread-create", "let t () = Thread.create (fun () -> ()) ()", "restricted-module",
         symbol="Thread.create"),
    Case("thread-event-channel", "let c () = Event.new_channel ()", "restricted-module",
         symbol="Event.new_channel"),
    Case("gc-finalise", "let f (x : int ref) = Gc.finalise ignore x", "restricted-module",
         symbol="Stdlib.Gc.finalise"),
    Case("gc-create-alarm", "let a () = Gc.create_alarm ignore", "restricted-module",
         symbol="Stdlib.Gc.create_alarm"),
    Case("gc-memprof",
         "let s () = Gc.Memprof.start ~sampling_rate:1.0 Gc.Memprof.null_tracker",
         "restricted-module", symbol="Stdlib.Gc.Memprof.start"),
    Case("oo-copy", "let c (o : < x : int >) = Oo.copy o", "restricted-module",
         symbol="Stdlib.Oo.copy"),
    Case("std-exit", "module X = Std_exit", "restricted-module", symbol="Std_exit"),
    Case("runtime-events-start", "let s () = Runtime_events.start ()", "restricted-module",
         symbol="Runtime_events.start"),
    # Arg, In_channel, Out_channel and LargeFile are refused whole as ambient
    # process I/O, under the existing restricted-value rule name.
    Case("stdlib-arg-current", "let c () = !Arg.current", "restricted-value",
         symbol="Stdlib.Arg.current"),
    Case("stdlib-largefile", "let p c = LargeFile.pos_in c", "restricted-value",
         symbol="Stdlib.LargeFile.pos_in"),
    Case("stdlib-sys-through-stdlib-alias",
         "module S = Stdlib\nlet c = S.Sys.command", "restricted-module",
         symbol="Stdlib__Sys.command", line=2),
    Case("stdlib-unknown-module",
         # A synthetic Stdlib__ unit stands in for a module added by a future
         # OCaml release: unreviewed Stdlib modules are refused.
         "let x = Stdlib__Newmod.value", "restricted-module", symbol="Stdlib__Newmod.value",
         support=(("stdlib__Newmod.ml", "let value = 1\n"),)),

    # Allowed modules with reviewed value exclusions.
    Case("printexc-register-printer", "let () = Printexc.register_printer (fun _ -> None)",
         "restricted-value", symbol="Stdlib.Printexc.register_printer"),
    Case("printexc-record-backtrace", "let () = Printexc.record_backtrace true",
         "restricted-value", symbol="Stdlib.Printexc.record_backtrace"),
    Case("printexc-catch", "let c f x = Printexc.catch f x", "restricted-value",
         symbol="Stdlib.Printexc.catch", flags=("-alert", "-deprecated")),
    Case("printexc-default-handler", "let h = Printexc.default_uncaught_exception_handler",
         "restricted-value", symbol="Stdlib.Printexc.default_uncaught_exception_handler"),
    Case("printexc-set-handler", "let s = Printexc.set_uncaught_exception_handler",
         "restricted-value", symbol="Stdlib.Printexc.set_uncaught_exception_handler"),
    Case("filename-temp-dir", 'let d () = Filename.temp_dir "a" "b"', "restricted-value",
         symbol="Stdlib.Filename.temp_dir"),
    Case("filename-set-temp-dir-name", 'let () = Filename.set_temp_dir_name "/tmp"',
         "restricted-value", symbol="Stdlib.Filename.set_temp_dir_name"),
    Case("filename-get-temp-dir-name", "let d () = Filename.get_temp_dir_name ()",
         "restricted-value", symbol="Stdlib.Filename.get_temp_dir_name"),
    Case("stdlib-exit", "let stop () = exit 3", "restricted-value", symbol="Stdlib.exit"),
    Case("stdlib-at-exit", "let () = at_exit (fun () -> ())", "restricted-value",
         symbol="Stdlib.at_exit"),
    Case("stdlib-do-at-exit", "let run () = do_at_exit ()", "restricted-value",
         symbol="Stdlib.do_at_exit"),
    Case("stdlib-do-domain-local-at-exit",
         "let () = Stdlib.do_domain_local_at_exit := (fun () -> ())", "restricted-value",
         symbol="Stdlib.do_domain_local_at_exit"),
    Case("stdlib-exit-through-include",
         "module S = struct include Stdlib end\nlet stop = S.exit", "restricted-value",
         symbol="S.exit", line=2),
    Case("bytes-create", "let b n = Bytes.create n", "restricted-value",
         symbol="Stdlib.Bytes.create"),
    Case("bytes-extend", "let e b = Bytes.extend b 0 10", "restricted-value",
         symbol="Stdlib.Bytes.extend"),
    Case("bytes-create-through-alias", "module B = Bytes\nlet b n = B.create n",
         "restricted-value", symbol="Stdlib__Bytes.create", line=2),
    Case("bytes-create-through-include", "module B = struct include Bytes end\nlet b = B.create",
         "restricted-value", symbol="B.create", line=2),
    Case("bytes-create-through-stdlabels", "let b n = StdLabels.Bytes.create n",
         "restricted-value", symbol="Stdlib__BytesLabels.create"),
    Case("byteslabels-create", "let b n = BytesLabels.create n", "restricted-value",
         symbol="Stdlib.BytesLabels.create"),
    Case("byteslabels-extend", "let e b = BytesLabels.extend b ~left:0 ~right:10",
         "restricted-value", symbol="Stdlib.BytesLabels.extend"),
    Case("array-create-float", "let a n = Array.create_float n", "restricted-value",
         symbol="Stdlib.Array.create_float"),
    Case("arraylabels-create-float", "let a n = ArrayLabels.create_float n", "restricted-value",
         symbol="Stdlib.ArrayLabels.create_float"),
    Case("float-array-create", "let a n = Float.Array.create n", "restricted-value",
         symbol="Stdlib.Float.Array.create"),
    Case("float-arraylabels-create", "let a n = Float.ArrayLabels.create n", "restricted-value",
         symbol="Stdlib.Float.ArrayLabels.create"),
    Case("bigarray-array1-create",
         "let a n = Bigarray.Array1.create Bigarray.char Bigarray.c_layout n", "restricted-value",
         symbol="Stdlib.Bigarray.Array1.create"),
    Case("bigarray-genarray-create",
         "let a d = Bigarray.Genarray.create Bigarray.char Bigarray.c_layout d",
         "restricted-value", symbol="Stdlib.Bigarray.Genarray.create"),
    Case("string-unsafe-get", "let g s = String.unsafe_get s 0", "unsafe-memory",
         symbol="Stdlib.String.unsafe_get"),
    Case("bytes-unsafe-to-string", "let s b = Bytes.unsafe_to_string b", "unsafe-memory",
         symbol="Stdlib.Bytes.unsafe_to_string"),
    Case("stdlib-unsafe-really-input", "let r = unsafe_really_input", "unsafe-memory",
         symbol="Stdlib.unsafe_really_input"),
    Case("digest-blake128-file", "let d = Digest.BLAKE128.file", "restricted-value",
         symbol="Stdlib.Digest.BLAKE128.file"),
    Case("digest-md5-channel", "let d = Digest.MD5.channel", "restricted-value",
         symbol="Stdlib.Digest.MD5.channel"),
    Case("format-str-formatter", "let f = Format.str_formatter", "restricted-value",
         symbol="Stdlib.Format.str_formatter"),
    Case("format-flush-str-formatter", "let f = Format.flush_str_formatter", "restricted-value",
         symbol="Stdlib.Format.flush_str_formatter"),
    Case("format-stdbuf", "let b = Format.stdbuf", "restricted-value",
         symbol="Stdlib.Format.stdbuf"),
    Case("parsing-set-trace", "let t = Parsing.set_trace", "restricted-value",
         symbol="Stdlib.Parsing.set_trace"),
    Case("marshal-from-string", "let v s = Marshal.from_string s 0", "restricted-module",
         symbol="Stdlib.Marshal.from_string"),
    Case("stdlib-input-value", "let v c = input_value c", "restricted-value",
         symbol="Stdlib.input_value"),
    Case("format-safe-set-geometry", "let g () = Format.safe_set_geometry ~max_indent:2 ~margin:4",
         "restricted-value", symbol="Stdlib.Format.safe_set_geometry"),
    Case("format-update-geometry", "let g () = Format.update_geometry (fun g -> g)",
         "restricted-value", symbol="Stdlib.Format.update_geometry"),

    # Signature coercions give kept members fresh UIDs, so the use site no
    # longer names the Stdlib declaration. The coercion site is checked.
    Case("coerce-constraint-stdlib-exit",
         "module S = (Stdlib : sig val exit : int -> 'a end)\nlet stop () = S.exit 1",
         "restricted-value", symbol="Stdlib.exit", line=1),
    Case("coerce-include-constraint-stdlib-exit",
         "include (Stdlib : sig val exit : int -> 'a end)\nlet stop () = exit 1",
         "restricted-value", symbol="Stdlib.exit", line=1),
    Case("coerce-module-type-bytes",
         "module B : sig val create : int -> bytes end = Bytes\nlet b = B.create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=1),
    Case("coerce-named-module-type-bytes",
         "module type S = sig val create : int -> bytes end\nmodule B : S = Bytes\nlet b = B.create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=2),
    Case("coerce-constraint-bytes",
         "module B = (Bytes : sig val create : int -> bytes end)\nlet b = B.create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=1),
    Case("coerce-include-constraint-bytes",
         "include (Bytes : sig val create : int -> bytes end)\nlet b = create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=1),
    Case("coerce-constraint-structure-including-bytes",
         "module B = (struct include Bytes end : sig val create : int -> bytes end)\n"
         "let b = B.create 2", "restricted-value", symbol="Stdlib__Bytes.create", line=1),
    Case("coerce-constraint-stdlib-submodule",
         "module S = (Stdlib : sig module Bytes : sig val create : int -> bytes end end)\n"
         "let b = S.Bytes.create 2", "restricted-value", symbol="Stdlib__Bytes.create", line=1),
    Case("coerce-constraint-stdlib-gc-submodule",
         "module S = (Stdlib : sig module Gc : sig val compact : unit -> unit end end)\n"
         "let () = S.Gc.compact ()", "restricted-module", symbol="Stdlib.Gc", line=1),
    Case("coerce-constraint-printexc",
         "module P = (Printexc : sig val register_printer : (exn -> string option) -> unit end)\n"
         "let () = P.register_printer (fun _ -> None)", "restricted-value",
         symbol="Stdlib__Printexc.register_printer", line=1),
    Case("coerce-functor-bytes",
         "module F (X : sig val create : int -> bytes end) = struct let c = X.create end\n"
         "module M = F (Bytes)", "restricted-value", symbol="Stdlib__Bytes.create", line=2),
    Case("coerce-functor-stdlib-exit",
         "module F (X : sig val exit : int -> 'a end) = struct let e () = X.exit 1 end\n"
         "module M = F (Stdlib)", "restricted-value", symbol="Stdlib.exit", line=2),
    Case("coerce-functor-stdlib-open-in",
         "module F (X : sig val open_in : string -> in_channel end) = struct let o = X.open_in end\n"
         "module M = F (Stdlib)", "restricted-value", symbol="Stdlib.open_in", line=2),
    Case("coerce-functor-format-std-formatter",
         "module F (X : sig val std_formatter : Format.formatter end) = struct let f = X.std_formatter end\n"
         "module M = F (Format)", "restricted-value", symbol="Stdlib__Format.std_formatter", line=2),
    Case("coerce-functor-string-unsafe-get",
         "module F (X : sig val unsafe_get : string -> int -> char end) = struct let g = X.unsafe_get end\n"
         "module M = F (String)\nlet c = M.g \"\" 1000000", "unsafe-memory",
         symbol="Stdlib__String.unsafe_get", line=2),
    Case("coerce-pack-filename-temp-dir",
         "module type T = sig val temp_dir : ?temp_dir:string -> ?perms:int -> string -> string -> string end\n"
         "let m = (module Filename : T)\nmodule M = (val m)\nlet d () = M.temp_dir \"a\" \"b\"",
         "restricted-value", symbol="Stdlib__Filename.temp_dir", line=2),
    Case("coerce-pack-stdlib-exit",
         "module type E = sig val exit : int -> 'a end\n"
         "let m = (module Stdlib : E)\nmodule M = (val m)\nlet stop () = M.exit 1",
         "restricted-value", symbol="Stdlib.exit", line=2),
    Case("coerce-unit-interface-bytes",
         # The unit's interface is a coercion too: other units see only the
         # interface's UID for create.
         "include Bytes", "restricted-value", symbol="Stdlib__Bytes.create", line=1,
         support=(("fixture.mli", "val create : int -> bytes\n"),)),
    Case("coerce-functor-result-constraint",
         "module F : functor (X : sig end) -> sig val create : int -> bytes end =\n"
         "  functor (X : sig end) -> Bytes\nmodule M = F (struct end)\nlet b = M.create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=1),
    Case("coerce-unit-interface-functor-result",
         "module F (X : sig end) = Bytes", "restricted-value", symbol="Stdlib__Bytes.create",
         line=1, support=(("fixture.mli",
                           "module F : functor (X : sig end) -> sig val create : int -> bytes end\n"),)),
    # An abstract module type in the target exposes no member, yet the
    # application result re-exports the source with the actual argument's
    # module type. Every member of the source is checked as kept.
    Case("coerce-abstract-modtype-functor-bytes",
         "module type T = sig val create : int -> bytes end\n"
         "module F (X : sig module type S module M : S end) = X.M\n"
         "module R = F (struct module type S = T module M = Bytes end)\nlet b = R.create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=3),
    Case("coerce-abstract-modtype-functor-stdlib-exit",
         "module type T = sig val exit : int -> unit end\n"
         "module F (X : sig module type S module M : S end) = X.M\n"
         "module R = F (struct module type S = T module M = Stdlib end)\nlet stop () = R.exit 1",
         "restricted-value", symbol="Stdlib.exit", line=3),
    Case("coerce-abstract-modtype-named-parameter",
         "module type T = sig val exit : int -> unit end\n"
         "module type P = sig module type S module M : S end\nmodule F (X : P) = X.M\n"
         "module R = F (struct module type S = T module M = Stdlib end)\nlet stop () = R.exit 1",
         "restricted-value", symbol="Stdlib.exit", line=4),
    Case("coerce-abstract-modtype-include",
         "module type T = sig val create : int -> bytes end\n"
         "module F (X : sig module type S module M : S end) = X.M\n"
         "include F (struct module type S = T module M = Bytes end)\nlet b = create 2",
         "restricted-value", symbol="Stdlib__Bytes.create", line=3),
    Case("coerce-abstract-modtype-nested-result",
         "module type T = sig val exit : int -> unit end\n"
         "module F (X : sig module type S module M : S end) = struct module N = X.M end\n"
         "module R = F (struct module type S = T module M = Stdlib end)\nlet e () = R.N.exit 1",
         "restricted-value", symbol="Stdlib.exit", line=3),
    Case("coerce-abstract-modtype-bound-argument",
         "module type T = sig val create : int -> bytes end\n"
         "module F (X : sig module type S module M : S end) = X.M\n"
         "module A = struct module type S = T module M = Bytes end\nmodule R = F (A)\n"
         "let b = R.create 2", "restricted-value", symbol="Stdlib__Bytes.create", line=4),
    Case("coerce-abstract-modtype-structure-including-bytes",
         "module type T = sig val create : int -> bytes end\n"
         "module F (X : sig module type S module M : S end) = X.M\n"
         "module R = F (struct module type S = T module M = struct include Bytes end end)\n"
         "let b = R.create 2", "restricted-value", symbol="Stdlib__Bytes.create", line=3),
    # The unit interface keeps the live (last) same-named item.
    Case("coerce-unit-interface-shadowing-include-bytes",
         "let create (_ : int) = Bytes.empty\ninclude Bytes", "restricted-value",
         symbol="Stdlib__Bytes.create", line=1,
         support=(("fixture.mli", "val create : int -> bytes\n"),)),
    Case("control-unit-interface-safe-override",
         "include Bytes\nlet create (_ : int) = Bytes.empty", ACCEPT,
         support=(("fixture.mli", "val create : int -> bytes\n"),)),
    Case("control-constraint-safe-override",
         "module B = (struct include Bytes let create (_ : int) = Bytes.empty end\n"
         "  : sig val create : int -> bytes end)\nlet b = B.create 2", ACCEPT),
    # A .cmi that is not the interface the .cmt was compiled against.
    Case("coerce-unit-interface-foreign-cmi",
         "include Bytes", "error", support=(("fixture.mli", "val create : int -> bytes\n"),),
         swap_interface="val length : bytes -> int\n",
         error=r"cannot inspect artifact: compiled interface .*/fixture\.cmi does not match .*"),
    Case("control-abstract-modtype-user-module",
         "module type T = sig val f : int -> int end\n"
         "module F (X : sig module type S module M : S end) = X.M\n"
         "module R = F (struct module type S = T module M = struct let f x = x + 1 end end)\n"
         "let y = R.f 1", ACCEPT),
    # Coercion positive controls: kept members without exclusions.
    Case("control-coerce-stdlib-functors",
         "module SM = Map.Make (String)\nmodule SS = Set.Make (Int)\n"
         "module H = Hashtbl.Make (struct type t = int let equal = Int.equal let hash = Hashtbl.hash end)\n"
         "let x = SM.cardinal SM.empty + SS.cardinal SS.empty + H.length (H.create 1)", ACCEPT),
    Case("control-coerce-pack-and-constraints",
         "module type LEN = sig val length : string -> int end\n"
         "let m = (module String : LEN)\n"
         "module L : sig val length : 'a list -> int end = List\n"
         "include (List : sig val map : ('a -> 'b) -> 'a list -> 'b list end)\n"
         "module S = struct include String let extra = 1 end\n"
         "let n = L.length (map succ [1]) + S.length \"a\" + S.extra", ACCEPT),
    Case("control-coerce-unit-interface",
         "include String\nlet extra = 1", ACCEPT,
         support=(("fixture.mli", "val length : string -> int\nval extra : int\n"),)),
    Case("control-format-stag-fields",
         "let funcs (f : Format.formatter) =\n"
         "  let s = Format.pp_get_formatter_stag_functions f () in\n"
         "  Format.pp_set_formatter_stag_functions f { s with Format.print_open_stag = (fun _ -> ()) }\n"
         "let g (s : Format.formatter_stag_functions) = s.Format.print_close_stag", ACCEPT),

    # Stdlib positive controls.
    Case("control-stdlib-collections",
         "module SM = Map.Make (String)\nmodule SS = Set.Make (Int)\n"
         "let m = SM.add \"a\" 1 SM.empty\nlet s = SS.of_list [3; 1]\n"
         "let l = List.map succ [1; 2] @ ListLabels.map ~f:pred [3]\n"
         "let h = let t = Hashtbl.create 8 in Hashtbl.replace t 1 \"a\"; Hashtbl.find_opt t 1\n"
         "let q = let q = Queue.create () in Queue.push 1 q; Queue.length q\n"
         "let st = let s = Stack.create () in Stack.push 1 s; Stack.top s\n"
         "let sq = Seq.take 2 (Seq.ints 0) |> List.of_seq\n"
         "let a = Array.make 3 0 |> Array.map succ\n"
         "let al = ArrayLabels.init 2 ~f:Fun.id\n"
         "let d = let d = Dynarray.create () in Dynarray.add_last d 1; Dynarray.to_list d\n"
         "let ia = Iarray.of_list [1]\n"
         "let ml : (int, int) MoreLabels.Hashtbl.t = MoreLabels.Hashtbl.create 1\n"
         "let sl = StdLabels.List.length [1]", ACCEPT),
    Case("control-stdlib-data",
         "let s = String.concat \",\" [\"a\"; String.uppercase_ascii \"b\"]\n"
         "let b = Bytes.make 4 'x' |> Bytes.to_string\n"
         "let bl = BytesLabels.init 2 ~f:(fun _ -> 'y')\n"
         "let buf = let b = Buffer.create 8 in Buffer.add_string b s; Buffer.contents b\n"
         "let o = Option.map succ (Some 1)\nlet r = Result.map succ (Ok 1)\n"
         "let e : (int, string) Either.t = Either.Left 1\n"
         "let i = Int.max 1 2 + Int32.to_int 3l + Int64.to_int 4L + Nativeint.to_int 5n\n"
         "let f = Float.add 1.5 2.0 *. Float.pi +. sqrt 2.0\n"
         "let fa = Float.Array.make 2 0.0\n"
         "let c = Char.code 'a' + Uchar.to_int (Uchar.of_int 65)\n"
         "let bo = Bool.to_string true ^ Unit.to_string ()\n"
         "let cx = Complex.add Complex.one Complex.i\n"
         "let ba = Bigarray.Array1.init Bigarray.char Bigarray.c_layout 4 (fun _ -> 'a')\n"
         "let p = Pair.fst (1, 2)\n"
         "let dg = Digest.to_hex (Digest.string \"x\") ^ Digest.BLAKE128.to_hex (Digest.BLAKE128.string \"y\")\n"
         "let fn = Filename.concat \"a\" \"b\" ^ Filename.basename \"/c/d\"\n"
         "let ex = Printexc.to_string Not_found\n"
         "let rnd = Random.State.int (Random.State.make [| 1 |]) 10\n"
         "let lx = Lexing.from_string \"abc\"\n"
         "let w : int ref Weak.t = Weak.create 1", ACCEPT),
    Case("control-stdlib-formatting",
         "let s = Printf.sprintf \"%d %s\" 1 \"a\"\n"
         "let t = Format.asprintf \"%a\" Format.pp_print_int 3\n"
         "let u = let b = Buffer.create 4 in Printf.bprintf b \"%d\" 1; Buffer.contents b\n"
         "let v = Printf.ksprintf String.length \"%s\" \"x\"\n"
         "let w : (int -> string, unit, string) format = \"%d\"\n"
         "let x : (int -> string, unit, string, string, string, string) format6 = w ^^ \"\"\n"
         "let y = string_of_format w", ACCEPT),
    Case("control-stdlib-concurrency-primitives",
         "let m = Mutex.create ()\nlet c = Condition.create ()\n"
         "let s = Semaphore.Binary.make true\nlet a = Atomic.make 0\n"
         "let v = Mutex.protect m (fun () -> Atomic.incr a; Atomic.get a)\n"
         "let l = lazy (v + 1)\nlet z = Lazy.force l\n"
         "let p = Fun.protect ~finally:ignore (fun () -> z)", ACCEPT),
    Case("control-stdlib-exceptions-and-constructors",
         "let f () = raise Exit\nlet g = function Exit -> 1 | Not_found -> 2 | _ -> 3\n"
         "let h = function Ok x -> x | Error _ -> 0\nlet i = Stdlib.Ok 1\n"
         "let j = match classify_float 1.0 with FP_nan -> 0 | _ -> 1\n"
         "let k = [Open_rdonly; Open_text]\n"
         "let l = try failwith \"x\" with Failure _ | Invalid_argument _ -> 0", ACCEPT),
    Case("control-local-stdlib-names",
         "module Gc = struct let finalise _ _ = () end\nlet () = Gc.finalise () ()\n"
         "module Callback = struct let register _ _ = () end\nlet () = Callback.register 1 2\n"
         "module Domain = struct let spawn f = f () end\nlet d = Domain.spawn (fun () -> 1)\n"
         "module Bytes = struct let create n = n end\nlet b = Bytes.create 1\n"
         "let exit = 1\nlet at_exit f = f\nlet e = exit + at_exit 2\n"
         "let temp_dir = \"x\"\nlet record = { contents = temp_dir }", ACCEPT),
    Case("control-class-let-open",
         "class c = let open String in object method x = length \"a\" end\n"
         "let v = (new c)#x", ACCEPT),

    # Positive controls: harmless names and ordinary language features.
    Case("control-user-classes-and-objects",
         "class counter = object val mutable n = 0 method incr = n <- n + 1; n end\n"
         "class type countable = object method incr : int end\n"
         "class twice = object inherit counter method twice = 2 end\n"
         "let use (c : #countable) = c#incr\n"
         "let c = new counter\nlet o = object method x = 1 end\n"
         "let v = use c + o#x + (new twice)#twice", ACCEPT),
    Case("control-local-postgresql-class",
         "module Postgresql = struct class connection = object method exec (s : string) = "
         "String.length s end end\n"
         "class c = Postgresql.connection\n"
         "let f (x : #Postgresql.connection) = x#exec \"a\"\n"
         "let v = f (new Postgresql.connection) + (new c)#exec \"b\"", ACCEPT),
    Case("control-user-letops",
         "let ( let* ) o f = Option.bind o f\n"
         "let ( and* ) a b = match a, b with Some a, Some b -> Some (a, b) | _ -> None\n"
         "let r = let* x = Some 1 and* y = Some 2 and* z = Some 3 in Some (x + y + z)", ACCEPT),
    Case("control-local-module-letops-named-restricted",
         "module Flag_engine = struct let ( let* ) x f = f x let ( and* ) a b = (a, b) end\n"
         "let g x y = Flag_engine.(let* a = x and* b = y in (a, b))", ACCEPT),
    Case("control-exception-match-and-try",
         "let f g = match g () with v -> v | exception Not_found -> 0\n"
         "let h g = try g () with Not_found | Exit -> 0", ACCEPT),
    Case("control-local-module-unix",
         "module Unix = struct let socket () = 1 end\nlet x = Unix.socket ()", ACCEPT),
    Case("control-local-module-sys",
         "module Sys = struct let command (s : string) = String.length s end\n"
         "let x = Sys.command \"ls\"", ACCEPT),
    Case("control-local-module-obj",
         "module Obj = struct let magic x = x end\nlet x = Obj.magic 1", ACCEPT),
    Case("control-local-module-postgresql",
         "module Postgresql = struct let connect () = () end\nlet x = Postgresql.connect ()", ACCEPT),
    Case("control-local-module-caqti",
         "module Caqti = struct module Template = struct let q = \"x\" end end\n"
         "let x = Caqti.Template.q", ACCEPT),
    Case("control-local-open-in",
         "let open_in name = String.length name\nlet x = open_in \"a\"", ACCEPT),
    Case("control-fields-system-magic",
         "type t = { system : int; magic : int }\n"
         "let f r = r.system + r.magic\nlet g = { system = 1; magic = 2 }", ACCEPT),
    Case("control-functor-parameter-obj",
         "module F (Obj : sig val magic : int -> int end) = struct let x = Obj.magic 1 end\n"
         "module M = F (struct let magic x = x end)", ACCEPT),
    Case("control-format-literals",
         "let s = Printf.sprintf \"%d %s\" 1 \"a\"\n"
         "let t = Format.asprintf \"%a\" Format.pp_print_int 3\n"
         "let u : (int -> string, unit, string) format = \"%d\"", ACCEPT),
    Case("control-lazy",
         "let l = lazy (1 + 1)\nlet v = match l with lazy x -> x\nlet w = Lazy.force l", ACCEPT),
    Case("control-module-rec",
         "module rec A : sig val f : int -> int end = struct\n"
         "  let f n = if n = 0 then 0 else B.g (n - 1) end\n"
         "and B : sig val g : int -> int end = struct let g n = A.f n end", ACCEPT),
    Case("control-user-class-interface",
         "class type countable = object method incr : int end\n"
         "class counter : countable\nval use : #countable -> int", ACCEPT, suffix=".mli"),

    # Persistent-root allowlist (Task 3). Ordinary code may name only Stdlib,
    # the approved facades, sibling units of its own build directory and
    # roots passed with a reviewed --allow-root. Restricted families keep
    # their restricted-module rule; any other root is unapproved-module.
    Case("root-caqti-query", 'let q = Caqti_query.of_string_exn "SELECT 1"', "restricted-module",
         packages=DEFAULT_PACKAGES + ("caqti.classic",)),
    Case("root-caqti-request", "module R = Caqti_request", "restricted-module",
         packages=DEFAULT_PACKAGES + ("caqti.classic",)),
    Case("root-caqti-blocking", "module R = Caqti_blocking", "restricted-module",
         packages=DEFAULT_PACKAGES + ("caqti.blocking",)),
    Case("root-eio-posix", "let run = Eio_posix.run", "restricted-module",
         packages=DEFAULT_PACKAGES + ("eio_posix",)),
    Case("root-eio-mock", "module R = Eio_mock", "restricted-module",
         packages=DEFAULT_PACKAGES + ("eio.mock",)),
    Case("root-eio-runtime-events", "module R = Eio_runtime_events", "restricted-module"),
    # Bigstringaf exposes unchecked off-heap memory: restricted (family).
    Case("root-bigstringaf-unsafe-get", "let g b = Bigstringaf.unsafe_get b 0", "restricted-module",
         symbol="Bigstringaf.unsafe_get"),
    Case("root-bigstringaf-blit", "let b = Bigstringaf.blit_to_bytes", "restricted-module"),
    Case("root-bigstringaf-create", "let b = Bigstringaf.create 8", "restricted-module",
         symbol="Bigstringaf.create", line=1),
    Case("root-thread", "let t = Thread.create", "restricted-module",
         packages=DEFAULT_PACKAGES + ("threads.posix",)),
    Case("root-event", "let c () = Event.new_channel ()", "restricted-module",
         packages=DEFAULT_PACKAGES + ("threads.posix",)),
    Case("root-runtime-events", "let s = Runtime_events.start", "restricted-module",
         packages=DEFAULT_PACKAGES + ("runtime_events",)),
    Case("root-fmt-pr", 'let () = Fmt.pr "x"', "unapproved-module",
         packages=DEFAULT_PACKAGES + ("fmt",)),
    Case("root-logs-set-reporter", "let r = Logs.set_reporter", "unapproved-module",
         packages=DEFAULT_PACKAGES + ("logs",)),
    Case("root-angstrom-unsafe", "let t = Angstrom.Unsafe.take", "unsafe-memory",
         packages=DEFAULT_PACKAGES + ("angstrom",)),
    Case("root-html-f", "module H = Html_f", "restricted-module",
         packages=DEFAULT_PACKAGES + ("tyxml.functor",)),
    Case("root-svg-f", "module S = Svg_f", "restricted-module",
         packages=DEFAULT_PACKAGES + ("tyxml.functor",)),
    Case("root-xml-print", "module X = Xml_print", "restricted-module"),
    Case("root-xml-wrap", "module X = Xml_wrap", "restricted-module"),
    Case("root-framework-policy", "let c = Framework_policy.Policy.check_cmt", "restricted-module"),
    Case("root-cohttp-header", "module H = Cohttp.Header", "unapproved-module"),
    Case("root-cstruct", "let c = Cstruct.of_bigarray", "unapproved-module"),
    # --allow-root lifts only the unapproved-module rule, on the exact root.
    Case("allow-root-fmt", 'let s = Fmt.str "x"', ACCEPT,
         packages=DEFAULT_PACKAGES + ("fmt",), checker_args=("--allow-root", "Fmt")),
    Case("allow-root-is-exact-not-family", "module T = Fmt_tty", "unapproved-module",
         packages=DEFAULT_PACKAGES + ("fmt.tty",), checker_args=("--allow-root", "Fmt")),
    Case("allow-root-keeps-unsafe-rule", "let t = Angstrom.Unsafe.take", "unsafe-memory",
         packages=DEFAULT_PACKAGES + ("angstrom",), checker_args=("--allow-root", "Angstrom")),
    # Positive controls: approved facades, siblings, boundary families.
    Case("control-approved-facades",
         'let u = Framework_core.Safe_url.of_string "/"\n'
         'let d t = Framework_view.View.page ~title:t []\n'
         "module H = Framework_http.Http", ACCEPT),
    Case("control-facade-domain-validation-not-domain",
         "let n = Framework_core.Domain_validation.code_name Framework_core.Domain_validation.Invalid",
         ACCEPT),
    Case("control-sibling-unit", "let y = Helper.x + 1", ACCEPT,
         support=(("helper.ml", "let x = 1\n"),)),
    Case("control-sibling-domain-prefix", "let y = Domain_rules.limit + 1", ACCEPT,
         support=(("domain_rules.ml", "let limit = 3\n"),)),
    # A wrapped unit never infers its prefix as a sibling root (fix round
    # 2), so the Domain-component control names App explicitly.
    Case("control-sibling-wrapped-domain-component", "let y = App__Domain_validation.limit", ACCEPT,
         support=(("app__Domain_validation.ml", "let limit = 3\n"),), checker_args=("--sibling", "App")),
    Case("sibling-wrapped-prefix-not-inferred", "let y = App__Domain_validation.limit", "unapproved-module",
         symbol="App__Domain_validation.limit", line=1,
         support=(("app__Domain_validation.ml", "let limit = 3\n"),)),
    # Fix round 3: a unit referenced only through a module alias under
    # -no-alias-deps is imported without a CRC, so it is not inferred as a
    # sibling (fail-closed). The reviewed workaround is --sibling NAME.
    Case("sibling-alias-only-no-alias-deps", "module H = Helper", "unapproved-module",
         symbol="Helper", line=1, support=(("helper.ml", "let x = 1\n"),), flags=("-no-alias-deps",)),
    Case("control-sibling-alias-only-explicit", "module H = Helper", ACCEPT,
         support=(("helper.ml", "let x = 1\n"),), flags=("-no-alias-deps",),
         checker_args=("--sibling", "Helper")),
    Case("control-checked-unit-domain-component", "let limit = 3", ACCEPT,
         unit="app__Domain_validation"),
    Case("control-checked-unit-domain-prefix", "let limit = 3", ACCEPT, unit="domain_rules"),
    # Reserved unit names: an ordinary unit may not take a restricted unit's
    # name (no self-UID skip; see ReservedLaundering for the copied-CMI case).
    # Exclusive: the unit's own declarations are not also reported through
    # the UID fallback once the unit is refused by name.
    Case("reserved-admission", "let x = 1\nlet y = x + 1", "reserved-module-name",
         unit="admission", symbol="Admission", line=1, exclusive=True),
    Case("reserved-admission-type-and-constructor",
         "type t = A | B of int\nlet v = A\nlet w = B 1\nexception E\nlet f () = raise E",
         "reserved-module-name", unit="admission", symbol="Admission", line=1, exclusive=True),
    Case("reserved-bigstringaf", "let x = 1", "reserved-module-name", unit="bigstringaf",
         symbol="Bigstringaf", line=1),
    # A unit named Unsafe (or Unsafe_*) would turn every reference to it
    # into an unsafe-memory report; the name itself is refused instead.
    Case("reserved-unsafe", "let x = 1", "reserved-module-name", unit="unsafe", symbol="Unsafe", line=1),
    Case("reserved-unsafe-family", "let x = 1", "reserved-module-name", unit="unsafe_helpers",
         symbol="Unsafe_helpers", line=1),
    Case("reserved-event", "let x = 1", "reserved-module-name", unit="event", symbol="Event", line=1),
    Case("reserved-thread", "let x = 1", "reserved-module-name", unit="thread", symbol="Thread", line=1),
    Case("reserved-runtime-events", "let x = 1", "reserved-module-name", unit="runtime_events",
         symbol="Runtime_events", line=1),
    Case("reserved-effect", "let x = 1", "reserved-module-name", unit="effect", symbol="Effect", line=1),
    Case("reserved-domain", "let x = 1", "reserved-module-name", unit="domain", symbol="Domain", line=1),
    Case("reserved-caqti-family", "let x = 1", "reserved-module-name", unit="caqti_helpers",
         symbol="Caqti_helpers", line=1),
    Case("reserved-wrapped-component", "let x = 1", "reserved-module-name", unit="app__Admission",
         symbol="App__Admission", line=1),
    Case("reserved-interface", "val x : int", "reserved-module-name", unit="admission", suffix=".mli",
         symbol="Admission", line=1),
]


def run_case(case):
    """Compile the case and run the checker. Returns (compilation, result)."""
    with tempfile.TemporaryDirectory(prefix="framework-policy-matrix-") as directory:
        root = pathlib.Path(directory)
        sources = []
        for filename, text in case.support:
            (root / filename).write_text(text)
            sources.append(filename)
        checked = case.unit + case.suffix
        (root / checked).write_text(case.source + "\n")
        sources.append(checked)
        if case.implementation is not None:
            (root / (case.unit + ".ml")).write_text(case.implementation)
            sources.append(case.unit + ".ml")
        compilation = subprocess.run(
            ["ocamlfind", "ocamlc", "-package", ",".join(case.packages), *INCLUDES, "-I", directory,
             "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", *case.flags, "-c", *sources],
            cwd=directory, capture_output=True, text=True,
        )
        if compilation.returncode != 0:
            return compilation, None
        if case.swap_interface is not None:
            other = root / "other"
            other.mkdir()
            (other / (case.unit + ".mli")).write_text(case.swap_interface)
            swapped = subprocess.run(
                ["ocamlfind", "ocamlc", "-c", case.unit + ".mli"],
                cwd=other, capture_output=True, text=True)
            if swapped.returncode != 0:
                return swapped, None
            (root / (case.unit + ".cmi")).write_bytes((other / (case.unit + ".cmi")).read_bytes())
        interface = case.suffix == ".mli"
        artifact = root / (case.unit + (".cmti" if interface else ".cmt"))
        mode = ["--interface"] if interface else []
        result = subprocess.run([CHECKER, *case.checker_args, *mode, str(artifact)],
                                capture_output=True, text=True)
        return compilation, result


def verdict(result):
    if result is None:
        return "COMPILE-FAIL"
    if result.returncode == 0:
        return "ACCEPTED"
    return "REJECTED " + " | ".join(result.stderr.split("\n")[:3]).strip()


class PolicyMatrix(unittest.TestCase):
    def check(self, case):
        compilation, result = run_case(case)
        self.assertIsNotNone(result, f"{case.name}: fixture failed to compile:\n{compilation.stderr}")
        if case.error is not None:
            self.assertEqual(result.returncode, 1,
                             f"{case.name}: expected an artifact error, got rc={result.returncode}:\n{result.stderr}")
            artifact = case.unit + (".cmti" if case.suffix == ".mli" else ".cmt")
            pattern = re.compile(rf".*/{re.escape(artifact)}: {case.error}")
            located = [entry for entry in result.stderr.splitlines() if pattern.fullmatch(entry)]
            self.assertTrue(located, f"{case.name}: expected {pattern.pattern} in:\n{result.stderr}")
        elif case.rule is ACCEPT:
            self.assertEqual(result.returncode, 0,
                             f"{case.name}: positive control rejected:\n{result.stderr}")
        else:
            self.assertEqual(result.returncode, 1,
                             f"{case.name}: expected {case.rule}, got rc={result.returncode}:\n{result.stderr}")
            # Anchor on the checked unit's own path and line at the start of the
            # diagnostic, never a substring of another file name.
            line = r"\d+" if case.line is None else str(case.line)
            symbol = r".+" if case.symbol is None else re.escape(case.symbol)
            pattern = re.compile(
                rf"{re.escape(case.unit + case.suffix)}:{line}: {re.escape(case.rule)}: {symbol}")
            located = [entry for entry in result.stderr.splitlines() if pattern.fullmatch(entry)]
            self.assertTrue(located, f"{case.name}: expected {pattern.pattern} in:\n{result.stderr}")
            if case.exclusive:
                self.assertEqual(located, [entry for entry in result.stderr.splitlines() if entry],
                                 f"{case.name}: expected only {pattern.pattern} in:\n{result.stderr}")


def _make_test(case):
    def test(self):
        self.check(case)
    return test


_seen = set()
for _case in CASES:
    assert _case.name not in _seen, _case.name
    _seen.add(_case.name)
    setattr(PolicyMatrix, "test_" + _case.name.replace("-", "_"), _make_test(_case))


class ReservedLaundering(unittest.TestCase):
    """Stress-test fixture: an ordinary admission.ml compiled against a copy of
    a real restricted Admission interface (matching CRC) re-exports a
    restricted value through an unchecked bridge. The checker must name the
    collision with reserved-module-name and never skip the unit's own UIDs."""

    def test_copied_cmi_laundering_is_reserved(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-launder-") as directory:
            root = pathlib.Path(directory)
            lib, app = root / "lib", root / "app"
            lib.mkdir()
            app.mkdir()
            interface = "val reserve : unit -> int\n"
            (lib / "admission.mli").write_text(interface)
            (lib / "admission.ml").write_text("let reserve () = 1\n")
            (lib / "bridge.ml").write_text("include Admission\n")
            compiled = subprocess.run(
                ["ocamlfind", "ocamlc", "-bin-annot", "-c", "admission.mli", "admission.ml", "bridge.ml"],
                cwd=lib, capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            (app / "admission.cmi").write_bytes((lib / "admission.cmi").read_bytes())
            (app / "admission.mli").write_text(interface)
            (app / "admission.ml").write_text("let reserve = Bridge.reserve\n")
            compiled = subprocess.run(
                ["ocamlfind", "ocamlc", "-I", str(lib), "-bin-annot", "-w", "+8+74",
                 "-warn-error", "+8+74", "-c", "admission.ml"],
                cwd=app, capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([CHECKER, str(app / "admission.cmt")], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("admission.ml:1: reserved-module-name: Admission", result.stderr.splitlines())


# Names neither --allow-root nor --sibling accepts: malformed, restricted,
# family members, reserved unit names and known capability-bearing roots.
REFUSED_ROOTS = [
    "fmt", "Fmt.Dump", "Fmt__X", "", "-x", "Eio", "Eio_posix", "Caqti_query",
    "Obj", "Unix", "Framework_policy", "Admission", "Stdlib", "Effect",
    "Bigstringaf", "Bigstringaf_extra", "Unsafe", "Unsafe_helpers",
    "Uring", "Iomux", "Cmdliner", "Bos", "Bos_setup", "Cstubs", "Cstubs_structs",
    "Mirage_crypto_rng_unix", "Ptime_clock", "Mtime_clock",
]


class AllowRootOption(unittest.TestCase):
    """--allow-root takes one capitalized unit root and never a restricted,
    reserved or known capability-bearing name; invalid values are usage
    errors (exit 2)."""

    def test_invalid_allow_root_values_are_refused(self):
        for value in REFUSED_ROOTS:
            with self.subTest(value=value):
                result = subprocess.run([CHECKER, "--allow-root", value, "missing.cmt"],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 2, result.stderr)

    def test_valid_allow_root_values_reach_the_artifact(self):
        for args in [["--allow-root", "Fmt"], ["--allow-root", "Uri", "--allow-root", "Ptime"]]:
            with self.subTest(args=args):
                result = subprocess.run([CHECKER, *args, "missing.cmt"], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertTrue(result.stderr.startswith("missing.cmt: "), result.stderr)


class SiblingOption(unittest.TestCase):
    """--sibling NAME is validated like --allow-root."""

    def test_invalid_sibling_values_are_refused(self):
        for value in REFUSED_ROOTS:
            with self.subTest(value=value):
                result = subprocess.run([CHECKER, "--sibling", value, "missing.cmt"],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 2, result.stderr)

    def test_valid_sibling_values_reach_the_artifact(self):
        for args in [["--sibling", "Helper"], ["--sibling", "Helper", "--allow-root", "Fmt", "--sibling", "Other"]]:
            with self.subTest(args=args):
                result = subprocess.run([CHECKER, *args, "missing.cmt"], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertTrue(result.stderr.startswith("missing.cmt: "), result.stderr)


def ocamlfind(args, cwd):
    result = subprocess.run(["ocamlfind", *args], cwd=cwd, capture_output=True, text=True)
    assert result.returncode == 0, (args, result.stderr)
    return result.stdout


SYNTHETIC_EXT = "let danger () = \"danger\"\n"


class SiblingProvenance(unittest.TestCase):
    """A .cmi in the artifact's directory is a sibling only when a .cmt or
    .cmti of that unit was compiled in the checked artifact's build
    directory against that exact interface (CRC), or the unit is named by
    --sibling. Copied third-party interfaces never approve their root."""

    def checker(self, artifact, *args):
        return subprocess.run([CHECKER, *args, str(artifact)], capture_output=True, text=True)

    def compile(self, app, *sources, includes=()):
        ocamlfind(["ocamlc", *[item for d in includes for item in ["-I", str(d)]], "-I", str(app),
                   "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", "-c", *sources], app)

    def assert_unapproved(self, result, unit, symbol, line=1):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(f"{unit}:{line}: unapproved-module: {symbol}", result.stderr.splitlines())

    def external_ext(self, root):
        lib = root / "lib"
        lib.mkdir()
        (lib / "ext.ml").write_text(SYNTHETIC_EXT)
        self.compile(lib, "ext.ml")
        return lib

    def test_copied_opam_fmt_interface_is_not_a_sibling(self):
        fmt = pathlib.Path(ocamlfind(["query", "fmt"], None).strip())
        for annotations in [(), ("fmt.cmt",), ("fmt.cmti",), ("fmt.cmt", "fmt.cmti")]:
            with self.subTest(annotations=annotations), \
                    tempfile.TemporaryDirectory(prefix="framework-policy-sibling-") as directory:
                app = pathlib.Path(directory)
                for name in ("fmt.cmi",) + annotations:
                    if (fmt / name).exists():
                        (app / name).write_bytes((fmt / name).read_bytes())
                (app / "fixture.ml").write_text('let () = Fmt.pr "x"\n')
                self.compile(app, "fixture.ml")
                self.assert_unapproved(self.checker(app / "fixture.cmt"), "fixture.ml", "Fmt.pr")

    def test_copied_synthetic_interface_is_not_a_sibling(self):
        for annotation in [None, "ext.cmt"]:
            with self.subTest(annotation=annotation), \
                    tempfile.TemporaryDirectory(prefix="framework-policy-sibling-") as directory:
                root = pathlib.Path(directory)
                lib = self.external_ext(root)
                app = root / "app"
                app.mkdir()
                for name in ["ext.cmi"] + ([annotation] if annotation else []):
                    (app / name).write_bytes((lib / name).read_bytes())
                (app / "fixture.ml").write_text("let d = Ext.danger ()\n")
                self.compile(app, "fixture.ml")
                self.assert_unapproved(self.checker(app / "fixture.cmt"), "fixture.ml", "Ext.danger")
                # A reviewed --sibling names the unit explicitly.
                self.assertEqual(self.checker(app / "fixture.cmt", "--sibling", "Ext").returncode, 0)

    def test_local_annotation_against_a_foreign_interface_is_not_a_sibling(self):
        # ext.cmti is compiled here (same build directory) but ext.cmi is
        # then replaced by the external interface: the CRCs differ.
        with tempfile.TemporaryDirectory(prefix="framework-policy-sibling-") as directory:
            root = pathlib.Path(directory)
            lib = self.external_ext(root)
            app = root / "app"
            app.mkdir()
            (app / "ext.mli").write_text("val other : int\n")
            self.compile(app, "ext.mli")
            (app / "ext.cmi").write_bytes((lib / "ext.cmi").read_bytes())
            (app / "fixture.ml").write_text("let d = Ext.danger ()\n")
            self.compile(app, "fixture.ml")
            self.assert_unapproved(self.checker(app / "fixture.cmt"), "fixture.ml", "Ext.danger")

    def compile_against(self, app, source, packages=()):
        # Run from [app]'s parent (one build directory for every unit) so the
        # package directories precede [app] in the load path: the artifact
        # imports the packages' interfaces even when a same-named unit exists
        # in [app].
        includes = [pathlib.Path(ocamlfind(["query", package], None).strip()) for package in packages]
        ocamlfind(["ocamlc", *[item for d in includes for item in ["-I", str(d)]], "-I", app.name,
                   "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", "-c", f"{app.name}/{source}"],
                  app.parent)

    def forged_siblings(self, units, source, packages):
        directory = tempfile.TemporaryDirectory(prefix="framework-policy-sibling-")
        self.addCleanup(directory.cleanup)
        app = pathlib.Path(directory.name) / "app"
        app.mkdir()
        for unit, text in units.items():
            (app / f"{unit}.ml").write_text(text)
            self.compile_against(app, f"{unit}.ml")
        (app / "fixture.ml").write_text(source)
        self.compile_against(app, "fixture.ml", packages)
        return self.checker(app / "fixture.cmt")

    def test_wrapped_local_unit_does_not_infer_its_prefix(self):
        # An empty fmt__x.ml compiled here must not approve the Fmt root.
        result = self.forged_siblings({"fmt__x": "let x = 1\n"}, 'let () = Fmt.pr "x"\n', ["fmt"])
        self.assert_unapproved(result, "app/fixture.ml", "Fmt.pr")

    def test_wrapped_local_capability_prefix_is_not_a_sibling(self):
        result = self.forged_siblings({"cmdliner__x": "let x = 1\n"},
                                      "let t = Cmdliner.Term.const ()\n", ["cmdliner"])
        self.assert_unapproved(result, "app/fixture.ml", "Cmdliner.Term.const")

    def test_wrapped_local_units_do_not_approve_bos_or_fpath(self):
        result = self.forged_siblings({"bos__x": "let x = 1\n", "fpath__x": "let x = 1\n"},
                                      'let f () = Bos.OS.File.delete (Fpath.v "/etc/x")\n', ["bos", "fpath"])
        self.assert_unapproved(result, "app/fixture.ml", "Bos.OS.File.delete")
        self.assert_unapproved(result, "app/fixture.ml", "Fpath.v")

    def test_local_capability_unit_is_not_a_sibling(self):
        # A genuine local unit with a capability root name is still refused.
        result = self.forged_siblings({"cmdliner": "let danger () = ()\n"},
                                      "let () = Cmdliner.danger ()\n", [])
        self.assert_unapproved(result, "app/fixture.ml", "Cmdliner.danger")

    def test_local_unit_shadowed_by_imported_interface_is_not_a_sibling(self):
        # fixture imports the package's Fmt CRC, not the local fmt.cmi's.
        result = self.forged_siblings({"fmt": "let x = 1\n"}, 'let () = Fmt.pr "x"\n', ["fmt"])
        self.assert_unapproved(result, "app/fixture.ml", "Fmt.pr")

    def test_local_unit_compiled_alongside_is_a_sibling(self):
        # Control for the rows above: the same layout with a genuine local
        # unit, also next to a package on the load path, is accepted.
        result = self.forged_siblings({"helper": "let x = 1\n"}, 'let () = ignore Helper.x\n', ["fmt"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def local_root_then(self, units, source, external=(), packages=()):
        # Like forged_siblings, but [app] precedes the package and external
        # directories in the load path, so the local unit X is the one the
        # artifact imports while wrapped X__* units resolve externally.
        directory = tempfile.TemporaryDirectory(prefix="framework-policy-sibling-")
        self.addCleanup(directory.cleanup)
        root = pathlib.Path(directory.name)
        app = root / "app"
        app.mkdir()
        includes = [str(d) for d in external] + \
            [ocamlfind(["query", package], None).strip() for package in packages]
        flags = ["-bin-annot", "-w", "+8+74", "-warn-error", "+8+74"]
        def build(source_name, extra=()):
            ocamlfind(["ocamlc", "-I", app.name, *[i for d in includes for i in ["-I", d]], *flags, *extra,
                       "-c", f"{app.name}/{source_name}"], root)
        for unit, text, extra in units:
            (app / f"{unit}.ml").write_text(text)
            build(f"{unit}.ml", extra)
        (app / "fixture.ml").write_text(source)
        build("fixture.ml")
        return app

    def external_wrapped_ext(self):
        # An external wrapped library: alias module ext.ml over ext__Danger.ml,
        # built in its own directory (its own build directory).
        directory = tempfile.TemporaryDirectory(prefix="framework-policy-sibling-ext-")
        self.addCleanup(directory.cleanup)
        lib = pathlib.Path(directory.name)
        (lib / "ext__Danger.ml").write_text('let run () = "danger"\n')
        (lib / "ext.ml").write_text("module Danger = Ext__Danger\n")
        ocamlfind(["ocamlc", "-I", ".", "-bin-annot", "-no-alias-deps", "-w", "-49",
                   "-c", "ext__Danger.ml", "ext.ml"], lib)
        return lib

    def test_inferred_root_does_not_approve_unrelated_wrapped_stdune_unit(self):
        # Reviewer probe q1: a genuine local stdune.ml imported by the
        # artifact must not approve the installed Stdune__Fpath.
        app = self.local_root_then(
            [("stdune", "let x = 1\n", ())],
            'let _ = Stdune.x\nlet () = Stdune__Fpath.unlink_no_err "/nonexistent"\n',
            packages=["stdune"])
        result = self.checker(app / "fixture.cmt")
        self.assert_unapproved(result, "app/fixture.ml", "Stdune__Fpath.unlink_no_err", line=2)

    def test_inferred_root_does_not_approve_external_wrapped_unit(self):
        lib = self.external_wrapped_ext()
        app = self.local_root_then([("ext", "let x = 1\n", ())],
                                   "let _ = Ext.x\nlet _ = Ext__Danger.run ()\n", external=[lib])
        result = self.checker(app / "fixture.cmt")
        self.assert_unapproved(result, "app/fixture.ml", "Ext__Danger.run", line=2)
        # An explicit (trusted build provenance) sibling list keeps root
        # semantics.
        self.assertEqual(self.checker(app / "fixture.cmt", "--sibling", "Ext").returncode, 0)

    def test_local_wrapped_library_is_accepted(self):
        # Control: a genuine local wrapped library (alias module lib.ml over
        # lib__Foo.ml, both compiled here and imported by the artifact).
        app = self.local_root_then(
            [("lib__Foo", "let x = 1\n", ()), ("lib", "module Foo = Lib__Foo\n", ("-no-alias-deps", "-w", "-49"))],
            "let y = Lib.Foo.x + Lib__Foo.x\n")
        result = self.checker(app / "fixture.cmt")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_dune_style_wrapped_member_is_accepted(self):
        # Control mirroring dune (probe t3r3 e1): members compiled with
        # -no-alias-deps -open App against the alias module app.ml.
        directory = tempfile.TemporaryDirectory(prefix="framework-policy-sibling-")
        self.addCleanup(directory.cleanup)
        app = pathlib.Path(directory.name)
        (app / "app.ml").write_text("module Helper = App__Helper\nmodule Main = App__Main\n")
        (app / "app__Helper.ml").write_text("let x = 1\n")
        (app / "app__Main.ml").write_text("let y = Helper.x\n")
        base = ["ocamlc", "-I", ".", "-bin-annot", "-no-alias-deps", "-w", "+8+74", "-warn-error", "+8+74"]
        ocamlfind([*base, "-w", "-49", "-c", "app.ml"], app)
        ocamlfind([*base, "-open", "App", "-c", "app__Helper.ml"], app)
        ocamlfind([*base, "-open", "App", "-c", "app__Main.ml"], app)
        result = self.checker(app / "app__Main.cmt")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_legitimate_siblings_are_accepted(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-sibling-") as directory:
            app = pathlib.Path(directory)
            (app / "helper.ml").write_text("let x = 1\n")
            (app / "shape.mli").write_text("type t = int\n")
            (app / "typed.mli").write_text("val y : int\n")
            (app / "typed.ml").write_text("let y = 2\n")
            (app / "fixture.ml").write_text("let z : Shape.t = Helper.x + Typed.y\n")
            self.compile(app, "helper.ml", "shape.mli", "typed.mli", "typed.ml", "fixture.ml")
            self.assertEqual(self.checker(app / "fixture.cmt").returncode, 0,
                             self.checker(app / "fixture.cmt").stderr)
            # Explicit --sibling replaces directory inference.
            result = self.checker(app / "fixture.cmt", "--sibling", "Helper")
            self.assert_unapproved(result, "fixture.ml", "Typed.y")
            self.assertEqual(self.checker(app / "fixture.cmt", "--sibling", "Helper", "--sibling", "Shape",
                                          "--sibling", "Typed").returncode, 0)


if __name__ == "__main__":
    if REPORT:
        for case in CASES:
            expected = "accept" if case.rule is ACCEPT else case.rule
            compilation, result = run_case(case)
            detail = compilation.stderr.strip().replace("\n", " ")[:300] if result is None else ""
            print(f"{case.name:48} expect={expected:18} {verdict(result)} {detail}".rstrip())
    else:
        unittest.main()
