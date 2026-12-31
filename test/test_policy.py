import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

CHECKER = str(pathlib.Path(sys.argv[1]).resolve())
INCLUDES = [item for value in sys.argv[2:] for item in ["-I", str(pathlib.Path(value).resolve().parent)]]
sys.argv[1:] = []
# Reviewed extra persistent roots (beyond the built-in approved facades and
# sibling units): the crypto and signed-URL application facades whose public
# surface this harness accepts. Negative rows run with the same roots, so
# they prove the restriction, not the allowlist.
ALLOW_ROOTS = ["--allow-root", "Framework_crypto", "--allow-root", "Framework_signed_url"]


class PolicyTests(unittest.TestCase):
    def check_source(self, source, flags=(), suffix=".ml", support=None, interface=False,
                     implementation=None, roots=()):
        with tempfile.TemporaryDirectory(prefix="framework-policy-") as directory:
            path = pathlib.Path(directory) / ("fixture" + suffix)
            path.write_text(source)
            sources = [str(path)]
            if support is not None:
                bridge = path.with_name("bridge.ml")
                bridge.write_text(support)
                sources.insert(0, str(bridge))
            if implementation is not None:
                impl = path.with_suffix(".ml")
                impl.write_text(implementation)
                sources.append(str(impl))
            compilation = subprocess.run(
                ["ocamlfind", "ocamlc", "-package", "eio,cohttp-eio,tyxml,caqti-eio,postgresql", *INCLUDES, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", *flags, "-c", *sources],
                cwd=directory, capture_output=True, text=True,
            )
            self.assertEqual(compilation.returncode, 0, compilation.stderr)
            artifact = path.with_suffix(".cmti" if suffix == ".mli" else ".cmt")
            mode = ["--interface"] if interface else []
            extra = [item for root in roots for item in ("--allow-root", root)]
            return subprocess.run([CHECKER, *ALLOW_ROOTS, *extra, *mode, str(artifact)],
                                  capture_output=True, text=True)

    def test_safe_code_is_accepted(self):
        result = self.check_source("let increment x = x + 1\n")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_application_symbols_are_not_restricted_by_spelling(self):
        for source in [
            'module Metrics = struct let output_value = string_of_int end\nlet result = Metrics.output_value 5',
            'module Obj = struct let magic x = x end\nlet result = Obj.magic 5',
            'module Array = struct let unsafe_get x = x end\nmodule A = Array\nlet result = A.unsafe_get 5',
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_forbidden_symbols_are_rejected(self):
        fixtures = [
            ("let cast x = Obj.magic x", "restricted-module"),
            ("module Hidden = Obj\nlet cast = Hidden.magic", "restricted-module"),
            ("module S = Stdlib\nmodule Hidden = S.Obj\nlet cast = Hidden.magic", "restricted-module"),
            ("module type CAST = sig val magic : 'a -> 'b end\nlet cast = (module Obj : CAST)", "restricted-module"),
            ("let serialize x = Marshal.to_string x []", "restricted-module"),
            ("let serialize channel x = output_value channel x", "restricted-value"),
            ("let get a i = Array.unsafe_get a i", "unsafe-memory"),
            ("module A = Array\nlet get a i = A.unsafe_get a i", "unsafe-memory"),
            ("module A = struct include Array end\nlet get = A.unsafe_get", "unsafe-memory"),
            ("module S = struct include Stdlib end\nlet serialize = S.output_value", "restricted-value"),
            ("external cast : 'a -> 'b = \"%identity\"", "external-declaration"),
            ("let read name = open_in name", "restricted-value"),
            ("let read name = In_channel.open_bin name", "restricted-value"),
            ("let read name = In_channel.with_open_text name (fun _ -> ())", "restricted-value"),
            ("let write name = Out_channel.open_text name", "restricted-value"),
            ("let write name = Out_channel.with_open_bin name (fun _ -> ())", "restricted-value"),
            ("let temporary () = Filename.temp_file \"app\" \"tmp\"", "restricted-value"),
            ("let temporary () = Filename.open_temp_file \"app\" \"tmp\"", "restricted-value"),
            ("module Input = In_channel\nlet read = Input.open_bin", "restricted-value"),
            ("module Input = struct include In_channel end\nlet read = Input.open_bin", "restricted-value"),
            ("let command text = Sys.command text", "restricted-module"),
            ("let socket () = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0", "restricted-module"),
            ("module Raw = Cohttp_eio", "restricted-module"),
            ("module Raw = Eio.Net", "restricted-module"),
            ("module Raw = Tyxml.Html", "restricted-module"),
            ("module S = Framework_signed_url_internal\nlet x = S.claim_digest", "restricted-module"),
            ("let s = Framework_signed_url_once.store", "restricted-module"),
            ("module O = Framework_signed_url_once\nlet r = O.route_once", "restricted-module"),
            ("module O = struct include Framework_signed_url_once end\nlet r = O.route_once", "restricted-module"),
            ("let c = Framework_signed_url_once_internal.consume", "restricted-module"),
            ("module P = Framework_signed_url_once_internal\nlet c = P.consume", "restricted-module"),
            ("module type STORE = sig type store end\n"
             "let m = (module Framework_signed_url_once_internal : STORE)", "restricted-module"),
            ("[@@@warning \"-8\"]\nlet identity x = x", "warning-override"),
        ]
        for source, rule in fixtures:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, "unsafe source passed policy")
                self.assertIn(rule, result.stderr)

    def test_public_signed_url_surface_is_accepted(self):
        # Positive control for the restricted single-use owners: the reusable
        # public signed-link facade stays available to ordinary code.
        for source in [
            "let issue = Framework_signed_url.issue_once",
            "module S = Framework_signed_url\nlet route = S.route",
            "let refused : Framework_signed_url.error -> string =\n"
            "  function Framework_signed_url.Refused -> \"refused\"",
            "let issuer_id (issuer : unit Framework_signed_url.issuer) = issuer\n"
            "let verifier_id (verifier : unit Framework_signed_url.verifier) = verifier\n"
            "let endpoint_id (endpoint : (unit,unit) Framework_signed_url.endpoint) = endpoint\n"
            "let once_id (endpoint : (unit,unit) Framework_signed_url.once_endpoint) = endpoint\n"
            "let error_id (error : Framework_signed_url.error) = error",
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_ordinary_sinks_cannot_write_through_ambient_output(self):
        for source in [
            "let write = print_endline",
            "let write = Printf.printf",
            "let write = Stdlib.Printf.eprintf",
            "module F = struct include Format end\nlet write = F.printf",
            "let formatter = Format.std_formatter",
            "let formatter = Format.get_err_formatter",
            "let formatter = Format.formatter_of_out_channel",
            "let write = Out_channel.output_string",
            "let read = read_line",
            "let read = In_channel.input_line",
            "let output = Stdlib.stdout",
            "let copy = Buffer.output_buffer",
            "let checksum = Digest.file",
            "let arguments = Arg.read_arg",
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn("restricted-value", result.stderr)
        lawful = self.check_source(
            'let describe n = Printf.sprintf "%d" n\n'
            'let describe_format n = Format.asprintf "%d" n\n'
            'let buffer n = let out = Buffer.create 8 in '
            'Format.fprintf (Format.formatter_of_buffer out) "%d" n; Buffer.contents out')
        self.assertEqual(lawful.returncode, 0, lawful.stderr)

    def test_logging_sink_injection_is_reserved_for_adapters(self):
        for source in [
            "let create = Framework_core.Scoped_log.Adapter.sink",
            "let take = Framework_core.Scoped_log.Adapter.Buffer.drain",
            "let create = Framework_core.Scoped_log.Adapter.logger_with_errors",
            "let create = Framework_core.Scoped_log.Adapter.lifecycle_with_errors",
            "module L = struct include Framework_core.Scoped_log.Adapter end\nlet create = L.sink",
            "module L = Framework_core__Scoped_log.Adapter\nlet create = L.logger",
            "let count = Framework_core.Scoped_log.Adapter.Counters.create",
            "let read = Framework_core.Scoped_log.Adapter.Counters.snapshot",
            "module C = Framework_core.Scoped_log.Adapter.Counters\nlet wrap = C.sink",
            "module C = struct include Framework_core.Scoped_log.Adapter.Counters end\nlet bump = C.increment",
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn("restricted-module", result.stderr)
        lawful = self.check_source(
            "module L = Framework_core.Scoped_log\n"
            "let emit () = Option.map (fun logger -> L.emit logger Info Checkpoint) "
            "(Framework_http.Http.request_logger ())")
        self.assertEqual(lawful.returncode, 0, lawful.stderr)

    def test_trace_construction_is_reserved_for_adapters(self):
        for source in [
            "let make = Framework_core.Trace_id.Adapter.of_storage",
            "module T = struct include Framework_core.Trace_id.Adapter end\nlet make = T.of_bytes",
            "module T = Framework_core__Trace_id.Adapter\nlet make = T.of_storage",
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn("restricted-module", result.stderr)
        lawful = self.check_source(
            "let field () = Option.map Framework_core.Trace_id.log_field "
            "(Framework_http.Http.current_trace ())")
        self.assertEqual(lawful.returncode, 0, lawful.stderr)

    def test_database_boundary(self):
        for source in [
            'module Raw = Caqti.Template.Query',
            'module Native = Postgresql',
            'module DB = Framework_db',
            'let query = Framework_db.Query.table "notes"',
            'module Q = struct include Framework_db.Query end\nlet query = Q.table "notes"',
            'let configure = Framework_db.Postgres.Config.runtime',
            'let borrow = Framework_db.Postgres.in_work',
            'let enlist = Framework_db.Postgres.Work.with_tenant',
            'let lock = Framework_db.Query.lock_key',
            'module W = Framework_db.Postgres.Work\nlet lock = W.lock',
            'module W = struct include Framework_db.Postgres.Work end\nlet sample = W.wall_now',
            'module type W = module type of Framework_db.Postgres.Work',
            'module Raw = Framework_migrate.Migrator',
            'let status = Framework_db.Postgres.Monitor_adapter.status',
            'module M = Framework_db.Postgres.Monitor_adapter\nlet status = M.status',
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, "database boundary bypassed")
                self.assertIn("restricted-module", result.stderr)
        for source in [
            'let atomic = Framework_db.Postgres.Unit_of_work.run',
            'module Work = Framework_db.Postgres.Unit_of_work\nlet atomic = Work.run',
        ]:
            result = self.check_source(source)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_reserved_http_libraries(self):
        for owner in ("Framework_http_internal", "Framework_http_bootstrap"):
            for module in (owner + "__Reserved",):
                with self.subTest(module=module), tempfile.TemporaryDirectory() as directory:
                    root = pathlib.Path(directory)
                    (root / (module + ".ml")).write_text("let value = 1\n")
                    subprocess.run(["ocamlc", "-c", module + ".ml"], cwd=root, check=True)
                    result = self.check_source(f"let forwarded () = {module}.value", flags=("-I", directory))
                    self.assertNotEqual(result.returncode, 0, "reserved HTTP owner accepted")
                    self.assertIn("restricted-module", result.stderr)

    def test_http_owner_paths(self):
        sources = [
            "let wire = Framework_http_internal.Reply.wire",
            "module R = Framework_http_internal__Reply\nlet wire = R.wire",
            "let issue = Framework_http_internal.Reply.after_confirmed_issue",
            "module R = Framework_http_internal__Reply\nlet clear = R.after_confirmed_clear",
            "let install = Framework_http_internal.Reply.with_browser_request",
            "let install = Framework_http_internal.Reply.with_listener_request",
            "module O = Framework_http_internal__Browser_origin\nlet origin = O.loopback",
            "let enter = Framework_http_internal__Reply.with_browser_entry",
            "let stage = Framework_http_internal.Reply.stage_browser",
            "let read = Framework_http_internal.Reply.Browser_output.private_read",
            "module B = Framework_http_internal__Reply.Browser_output\nlet read = B.private_read",
            "let make ~role ~name ~path = "
            "Framework_http_internal.Declaration.browser_destination ~role ~name ~path",
            "type t = Framework_http_internal.Reply.t",
            "type t = Framework_http_internal__Reply.t",
            "let path e = e.Framework_http_internal.Declaration.name",
            "let name {Framework_http_internal.Declaration.name; _} = name",
            "let policy = Framework_http_internal.Declaration.Get",
            "let matches = function Framework_http_internal.Declaration.Head -> true | _ -> false",
            "module R = struct include Framework_http_internal.Reply end",
            "module type R = module type of Framework_http_internal.Reply",
            "module F(X : sig end) = struct end\nmodule M = F(Framework_http_internal.Output)",
            "module type R = sig module X : module type of Framework_http_internal.Scope end",
            "module B = Framework_http_bootstrap",
            "module type R = sig type t end\nlet packed = (module Framework_http_internal.Scope : R)",
        ]
        for source in sources:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn("restricted-module", result.stderr)
        result = self.check_source("let name e = e.Bridge.name", support="include Framework_http_internal.Declaration")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("restricted-module", result.stderr)
        lawful = self.check_source("module H = Framework_http.Http\n"
            "type response = H.response\nlet make : response = H.text \"ok\"\n"
            "let label ({H.name; _} : H.manifest_entry) = name\nlet path e = e.H.path")
        self.assertEqual(lawful.returncode, 0, lawful.stderr)

    def test_explicit_package_and_applicative_type_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "framework_http_internal__Types.ml").write_text(
                "module type S = sig type t end\ntype t = unit\nmodule F(X:S) = struct type t = X.t end")
            subprocess.run(["ocamlc", "-c", "framework_http_internal__Types.ml"], cwd=root, check=True)
            for source in [
                "type packed = (module Framework_http_internal__Types.S)",
                "module type S = Framework_http_internal__Types.S",
                "module F(X:sig type t end) = struct type t = X.t end\ntype t = F(Framework_http_internal__Types).t",
                "module X = struct type t = int end\ntype t = Framework_http_internal__Types.F(X).t",
            ]:
                with self.subTest(source=source):
                    result = self.check_source(source, flags=("-I", directory))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("restricted-module", result.stderr)

    def test_explicit_extension_and_pattern_paths(self):
        # Both units are inert compiler fixtures. Only their persistent owners differ.
        declarations = "exception Finished\ntype tag = [ `Ready ]\ntype t = ..\n"
        restricted = "Framework_http_internal__Syntax_fixture"
        ordinary = "Syntax_fixture"
        # Explicit public declarations have their own identities even when their
        # type equations or exception rebinding name implementation details.
        facade = (f"exception Finished = {restricted}.Finished\n"
                  f"type tag = {restricted}.tag\ntype t = {restricted}.t = ..")
        forms = [
            "exception Done = {owner}.Finished",
            "let descriptor () = [%extension_constructor {owner}.Finished]",
            "let accepts = function #{owner}.tag -> true | _ -> false",
            "type {owner}.t += Revision",
        ]
        with tempfile.TemporaryDirectory() as directory:
            for owner in (ordinary, restricted):
                unit = pathlib.Path(directory) / (owner + ".ml")
                unit.write_text(declarations)
                subprocess.run(["ocamlc", "-c", unit.name], cwd=directory, check=True)
            for form in forms:
                for owner, support, allowed in [
                    (ordinary, None, True),
                    (restricted, None, False),
                    ("Bridge", "include " + restricted, False),
                    ("Bridge", facade, True),
                ]:
                    with self.subTest(form=form, owner=owner, allowed=allowed):
                        # Syntax_fixture stands for an upstream ordinary library.
                        result = self.check_source(form.format(owner=owner),
                                                   flags=("-I", directory), support=support,
                                                   roots=(ordinary,))
                        if allowed:
                            self.assertEqual(result.returncode, 0, result.stderr)
                        else:
                            self.assertEqual(result.returncode, 1, result.stderr)
                            self.assertIn("fixture.ml:1: restricted-module:", result.stderr)
                with self.subTest(form=form, owner="local"):
                    source = f"module {restricted} = struct\n{declarations}end\n" + form.format(owner=restricted)
                    result = self.check_source(source)
                    self.assertEqual(result.returncode, 0, result.stderr)

    def test_crypto_boundary(self):
        for source in [
            'let denied = function Framework_crypto_internal.Error.Busy -> true | _ -> false',
            'module N = Framework_crypto_internal.Native',
            'module C = Framework_crypto_internal\nmodule N = C.Native\nlet parse = N.token_parse',
            'module Native = struct include Framework_crypto_internal.Native end\nlet parse = Native.token_parse',
            'module W = Framework_crypto_internal__Worker\nlet submit = W.run',
            'module W = struct include Framework_crypto_internal.Worker end\nlet submit = W.run',
            'module Provision = Framework_crypto_bootstrap.Provisioning',
            'module Wrapped = struct include Framework_crypto_bootstrap.Provisioning end\nlet export = Wrapped.token_to_wire',
            'let master = Framework_crypto_bootstrap.Provisioning.encryption_key_to_master',
            'module E = Framework_crypto_internal__Encryption\nlet import = E.encryption_key_of_master',
            'let seed = Framework_crypto_bootstrap.Provisioning.kem_private_key_to_seed',
            'module S = Framework_crypto_internal__Signing\nlet seed = S.private_key_to_seed',
            'let bootstrap = Framework_crypto_bootstrap.with_runtime',
            'let encode = Framework_crypto_persistence.Password.record_to_string',
            'let decode = Framework_crypto_internal.Password.record_of_string',
            'let encode = Framework_crypto_internal__Password.record_to_string',
            'module Storage = Framework_crypto_persistence\nmodule P = Storage.Password\nlet decode = P.record_of_string',
            'module P = struct include Framework_crypto_persistence.Password end\nlet encode = P.record_to_string',
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertNotEqual(result.returncode, 0, "crypto boundary bypassed")
                self.assertIn("restricted-module", result.stderr)
        for source in [
            'module E = Framework_crypto.Error\nlet is_busy = function E.Busy -> true | _ -> false',
            'open Framework_crypto.Error\nlet busy = Busy\nlet closed = function Closed -> true | _ -> false',
            'let busy (e : Framework_crypto.Error.t) = match e with Busy -> true | _ -> false',
            'let seal = Framework_crypto.Encryption.seal',
            'let encapsulate = Framework_crypto.Kem.encapsulate',
            'module S = struct include Framework_crypto.Signing end\nlet verify = S.verify',
            'let create = Framework_crypto.Token.create',
            'let input = Framework_crypto.Password.input',
            'let hash = Framework_crypto.Password.hash',
            'module P = struct include Framework_crypto.Password end\nlet verify = P.verify',
            'module T = struct include Framework_crypto.Token end\nlet digest = T.digest',
            'module E = Framework_crypto.Error\nlet code = E.code',
            'module K = Framework_crypto.Key_id\nlet make = K.make',
            'module P = Framework_crypto.Purpose (struct let name = "demo.session" end) ()\nlet create rt = Framework_crypto.Token.create rt P.value',
        ]:
            with self.subTest(source=source):
                result = self.check_source(source)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_crypto_persistence_reexport(self):
        result = self.check_source(
            "let export = Bridge.record_to_string",
            support="include Framework_crypto_persistence.Password",
        )
        self.assertNotEqual(result.returncode, 0, "credential storage boundary bypassed")
        self.assertIn("restricted-module", result.stderr)

    def test_unsafe_compiler_flag_is_rejected(self):
        result = self.check_source("let get a i = a.(i)", flags=("-unsafe",))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unsafe-build-flag", result.stderr)

    def test_disabled_warning_is_rejected(self):
        result = self.check_source("let identity x = x", flags=("-w", "-8"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("required-warning", result.stderr)

    def test_warning_attributes(self):
        # The payload enables a required warning. The policy is on the name itself.
        for name in ("warning", "ocaml.warning", "warnerror", "ocaml.warnerror"):
            for source in (
                '[@@@NAME "+8"]\nlet value = 1',
                'let[@NAME "+8"] value = 1',
                'let value = (1 [@NAME "+8"])',
                'module M = (struct let value = 1 end [@NAME "+8"])',
            ):
                with self.subTest(name=name, source=source):
                    self.assert_override(source.replace("NAME", name), name)
        self.assert_override('type t = (int [@warning "+8"])', "warning")
        self.assert_override('let f x = function[@warning "+8"] true -> x | false -> x', "warning")
        self.assert_override('module M : module type of struct\n'
                             '  let[@warning "+8"] count = function true -> 1 | false -> 0\nend',
                             "warning", interface=True, line=2)
        self.assert_override('val value : int [@@ocaml.warnerror "+8"]', "ocaml.warnerror",
                             interface=True)
        self.assertEqual(self.check_source('let[@fixture] value = 1').returncode, 0)

    def test_partial_match_warning_attributes(self):
        for name in ("warning", "ocaml.warning", "warnerror", "ocaml.warnerror"):
            for source in (
                f'[@@@{name} "-8"]\nlet count = function true -> 1',
                f'let[@{name} "-8"] count = function true -> 1',
                f'let count = ((function true -> 1) [@{name} "-8"])',
                f'module M = (struct let count = function true -> 1 end [@{name} "-8"])',
            ):
                with self.subTest(name=name, source=source):
                    self.assert_override(source, name)
        self.assert_override('module M : module type of struct\n'
                             '  let[@warning "-8"] count = function true -> 1\nend',
                             "warning", interface=True, line=2)

    def assert_override(self, source, name, interface=False, line=1):
        suffix = ".mli" if interface else ".ml"
        result = self.check_source(source, suffix=suffix, interface=interface)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(len(result.stderr.splitlines()), 1, result.stderr)
        self.assertTrue(result.stderr.endswith(f"fixture{suffix}:{line}: warning-override: {name}\n"),
                        result.stderr)

    def test_interface_floating_attribute(self):
        self.assert_override('[@@@warning "+8"]\nval value : int', "warning", interface=True)

    def test_interface_unit_of_work_alias_and_substitution(self):
        target = "Framework_db.Postgres.Unit_of_work"
        for operator, implementation in [
            ("=", f"module Work = {target}\nlet x = ()\n"),
            (":=", "let x = ()\n"),
        ]:
            with self.subTest(operator=operator):
                result = self.check_source(f"module Work {operator} {target}\nval x : unit\n",
                                           suffix=".mli", interface=True, implementation=implementation)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_interface_unit_of_work_wrapped_and_local_substitution(self):
        target = "Framework_db.Postgres.Unit_of_work"
        fixtures = [
            ("module Work := Framework_db__Postgres.Unit_of_work\n", ""),
            (f"module Local = {target}\nmodule Work := Local\n", f"module Local = {target}\n"),
        ]
        for signature, implementation in fixtures:
            with self.subTest(signature=signature):
                result = self.check_source(signature + "val x : unit\n", suffix=".mli",
                                           interface=True, implementation=implementation + "let x = ()\n")
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_interface_module_substitution(self):
        for owner, expected in [("String", 0), ("Scanf", 1)]:
            with self.subTest(owner=owner):
                result = self.check_source(f"module Selected := Stdlib.{owner}\nval value : unit",
                                           suffix=".mli", interface=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                if expected:
                    self.assertIn("fixture.mli:1: restricted-module: Stdlib.Scanf", result.stderr)

    def test_interface_restricted_module_substitution(self):
        for target in (
            "Framework_db",
            "Framework_db.Postgres",
            "Framework_db.Postgres.Work",
            "Framework_db__Postgres.Work",
            "Framework_http_internal.Reply",
            "Framework_crypto_persistence.Password",
        ):
            with self.subTest(target=target):
                result = self.check_source(f"module Selected := {target}\nval x : unit\n",
                                           suffix=".mli", interface=True)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f"fixture.mli:1: restricted-module: {target}\n", result.stderr)

        # The explicit target is an ordinary path, so the normalized owner decides.
        result = self.check_source("module Selected := Bridge.Executor\nval x : unit\n",
                                   suffix=".mli", interface=True,
                                   support="module Executor = Framework_db.Postgres.Work\n")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("fixture.mli:1: restricted-module: Framework_db__Postgres.Work\n", result.stderr)

    def test_account_owner_reexports_and_substitutions(self):
        for owner in ("Account_model", "Account_credentials", "Admission", "Account_service",
                      "Account_browser", "Account_bootstrap"):
            for operator in ("=", ":="):
                with self.subTest(owner=owner, operator=operator):
                    result = self.check_source(f"module Selected {operator} Bridge.Owner\nval value : unit\n",
                                               suffix=".mli", interface=True,
                                               support=f"module Owner = {owner}\n")
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(f"restricted-module: {owner}", result.stderr)
            result = self.check_source("include Bridge.Owner\n", support=f"module Owner = {owner}\n")
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn(f"restricted-module: {owner}", result.stderr)

    def test_include_checks_exported_module_aliases(self):
        for source, options in [
            ("include Bridge\n", {"support": "module Owner = Account_model\n"}),
            ("include Bridge\n", {"support": "module Nested = struct module Owner = Account_model end\n"}),
            ("include module type of Bridge\n", {
                "suffix": ".mli", "interface": True, "support": "module Owner = Account_model\n",
            }),
        ]:
            with self.subTest(source=source, options=options):
                result = self.check_source(source, **options)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("restricted-module: Account_model", result.stderr)

    def test_include_allows_public_module_aliases(self):
        for source, options in [
            ("include Framework_http\nlet reply = Http.text \"ok\"\n", {}),
            ("include module type of Framework_http\n", {"suffix": ".mli", "interface": True}),
            ("include Bridge\n", {"support": "module Owner = String\n"}),
            ("include Bridge\n", {"support": "module Work = Framework_db.Postgres.Unit_of_work\n"}),
            ("include struct module Nested = struct let count = 1 end module Alias = Nested end\n", {}),
            ("include struct module Nested = struct module Inner = String module Alias = Inner end end\n", {}),
        ]:
            with self.subTest(source=source, options=options):
                result = self.check_source(source, **options)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_expression_extra_attributes(self):
        self.assert_override('let value = ((1 : int) [@warning "+8"])', "warning")

    def test_artifact_kinds(self):
        for suffix, source, mode, kind in [
            (".mli", "val increment : int -> int", False, "implementation .cmt"),
            (".ml", "let increment x = x + 1", True, "interface .cmti"),
        ]:
            result = self.check_source(source, suffix=suffix, interface=mode)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("expected a complete " + kind + " artifact", result.stderr)

    def test_interface_policy(self):
        source = "module Public = Framework_http.Http\ntype t = Public.response"
        result = self.check_source(source, suffix=".mli", interface=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        for flags, diagnostic in [(("-w", "-8"), "required-warning: 8"),
                                  (("-warn-error", "-74"), "required-warning: 74"),
                                  (("-unsafe",), "unsafe-build-flag: -unsafe")]:
            result = self.check_source(source, flags=flags, suffix=".mli", interface=True)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn(diagnostic, result.stderr)
        result = self.check_source("module Native = Sys", suffix=".mli", interface=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("restricted-module: Stdlib.Sys", result.stderr)

    def test_missing_artifact_is_rejected(self):
        result = subprocess.run([CHECKER, "does-not-exist.cmt"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)

    def test_partial_match_fails_compilation(self):
        with tempfile.TemporaryDirectory(prefix="framework-compile-") as directory:
            path = pathlib.Path(directory) / "partial.ml"
            path.write_text("let extract = function Some x -> x\n")
            result = subprocess.run(
                ["ocamlc", "-w", "+8+74", "-warn-error", "+8+74", "-c", str(path)],
                cwd=directory, capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("partial-match", result.stderr)


# PostgreSQL TCP boundary (container-host plan, Task 2). Database TCP fails
# closed in the framework; only the inventoried native transport helper and
# physical WAL relay open outbound TCP. The other inventoried connects are not
# database paths: the test-only HTTP loopback client and the reviewed PQ HTTPS
# client helper of outbound-01 (lib/outbound_pq/native/client.c). Everything else
# under lib/ must neither connect a TCP socket nor link those objects.
# This is a source-grep heuristic over lib/, not a proof: it catches the
# connect and path spellings below, and code that hides them can evade it.
TCP_CONNECT_OWNERS = {
    "db_pq/native/driver_helper.c": "PID-bound PQ transport helper",
    "db_pq/native/wal_relay.c": "physical WAL relay",
    "testing/http/framework_test_http.ml": "test-only HTTP loopback client",
    "outbound_pq/native/client.c": "outbound PQ HTTPS helper",
}
# Outside lib/db_pq/native only these files name anything in it: the helper and relay
# digests, and the shared ML-DSA certificate-profile header (no socket code). Each
# must still name every listed file (stale check).
NATIVE_REFERENCE_OWNERS = {
    "db_pq/dune": {"helper_digest.ml"},
    "db_pq_server/dune": {"cert_policy.h"},
    "http_pq/dune": {"cert_policy.h"},
    "outbound_pq/dune": {"cert_policy.h"},
    "wal_receiver_startup/dune": {"wal_relay_digest.ml"},
}
# Only the WAL receiver startup names the relay, for its digest module.
RELAY_NAME_OWNERS = {"wal_receiver_startup/dune", "wal_receiver_startup/framework_wal_receiver_startup.ml"}
# The PQ transport helper's digest module is named only inside lib/db_pq. The PQ
# HTTP helper builds its own private Helper_digest in lib/http_pq, and the PQ
# outbound helper its Outbound_helper_digest in lib/outbound_pq, consumed only
# by the restricted framework_outbound_bootstrap.ml (outbound-01 Task 6).
HELPER_DIGEST_DIR = "db_pq"
HELPER_DIGEST_OWNERS = {"http_pq/dune", "http_pq/framework_http_pq_bootstrap.ml", "http_pq/native/build_helper.py",
                        "outbound_pq/dune", "outbound_pq/native/build_helper.py",
                        "outbound_pq/framework_outbound_bootstrap.ml"}
NATIVE_DIR = "db_pq/native"
_C_LIKE = {".c", ".h", ".cc", ".cpp", ".cxx", ".hh", ".hpp", ".m", ".mm", ".S", ".s"}
_SCRIPT = {".py", ".sh", ".bash", ".zsh", ".pl", ".rb", ".js", ".mjs", ".cjs", ".ts", ".awk", ".tcl", ".lua",
           ".php", ".mk"}
_ML = {".ml", ".mli", ".mll", ".mly", ".in"}
_SCANNED = _C_LIKE | _SCRIPT | _ML
# Task 4 fix round 1, M4: make files and dune.inc are scanned by name.
_MAKEFILES = {"Makefile", "GNUmakefile", "makefile"}
_DUNE_FILES = {"dune", "dune.inc"}
# A connect primitive is TCP only next to an inet form ...
_CONNECT = {
    "c": (re.compile(r"\bconnect(?:at)?\s*\(|\bBIO_(?:new|s|do)_connect\b"),
          re.compile(r"\b(?:AF_INET6?|PF_INET6?|sockaddr_in6?|getaddrinfo|BIO_(?:new|s|do)_connect)\b"
                     r"|\bsocket\s*\(\s*(?:2|10)\s*,")),
    "ml": (re.compile(r"\b(?:connect|open_connection|with_tcp_connect|getaddrinfo_stream)\b"),
           re.compile(r"ADDR_INET|`Tcp\b|\binet_addr|\bgetaddrinfo|\bPF_INET6?\b")),
    "script": (re.compile(r"\bcreate_connection\b|\.connect(?:_ex)?\s*\(|/dev/(?:tcp|udp)/"),
               re.compile(r"\bAF_INET6?\b|\bcreate_connection\b|/dev/(?:tcp|udp)/")),
}
# ... but these forms connect over TCP by default and are findings on their own
# (Task 2 review): Eio's with_tcp_connect, the raw connect syscall, Python's
# create_connection, HTTP clients and family-less sockets, the shell /dev/tcp
# redirection, and psql, nc or curl run from a script.
_TCP_ALONE = re.compile(
    r"\bwith_tcp_connect\b|\bSYS_connect\b|\b__NR_connect\b|\bcreate_connection\b|/dev/(?:tcp|udp)/"
    r"|\bCohttp_eio\.Client\b|\bHTTPS?Connection\b|\burlopen\b|\bsocket\.socket\(\s*\)")
# Task 3 review: Eio.Net.connect, Unix.connect and Unix.open_connection count alone
# (a Unix-socket use belongs to an inventoried owner), as does an OCaml external
# bound to the connect primitive; in C a numeric syscall or a dlsym of connect;
# in scripts numeric or imported socket constructors, asyncio connections, HTTP
# client libraries and Perl inet sockets.
_TCP_ALONE_BY_LANGUAGE = {
    "ml": re.compile(r"\bEio\.Net\.connect\b|\b(?:Unix|UnixLabels)\.(?:connect|open_connection)\b"
                     r"|\bexternal\b[^=]*?=\s*\"(?:caml_)?(?:unix_)?connect\""),
    "c": re.compile(r"\bsyscall\s*\(\s*(?:\d|\()|\bdlsym\s*\([^;]*?\"(?:_*)connect"),
    "script": re.compile(r"\bsocket\.socket\(\s*\d|^\s*from\s+socket\s+import\b[^\n]*(?:\bsocket\b|\*)"
                         r"|\basyncio\.open_connection\b|\bopen_connection\("
                         r"|^\s*(?:import|from)\s+(?:requests|httpx|aiohttp|urllib3)\b"
                         r"|\brequests\.(?:get|post|put|patch|delete|head|request|Session)\b"
                         r"|\bIO::Socket::(?:INET6?|IP)\b"
                         # Task 4 fix round 1, M4: an aliased socket module, PostgreSQL drivers,
                         # Ruby and JavaScript sockets and HTTP clients, and gawk's /inet files.
                         r"|^\s*import\s+socket\s+as\s+\w+"
                         r"|^\s*(?:import|from)\s+(?:psycopg2?|psycopg_pool|asyncpg|pg8000|aiopg)\b"
                         r"|\bTCPSocket\b|\bNet::HTTP\b|\bSocket\.tcp\b|\bPG\.connect\b"
                         r"|\bnet\.(?:connect|createConnection)\b"
                         r"|\brequire\(\s*['\"](?:node:)?(?:net|http|https|http2|tls)['\"]\s*\)"
                         r"|\bfrom\s+['\"](?:node:)?(?:net|http|https|http2|tls)['\"]|\bfetch\s*\("
                         r"|/inet[46]?/tcp/", re.MULTILINE),
}
_CLIENT = r"(?:psql|pg_dump|pg_dumpall|pg_restore|pg_basebackup|pg_isready|nc|ncat|netcat|curl|wget|socat|telnet)"
# A client as a command word, after a quote (argv element or shell string), or with
# any absolute or relative directory in front of it.
_SHELL_CLIENT = re.compile(
    rf"(?:^|[\s;&|(`\"'=]|\$\()(?:[\w.+\-]*/)*{_CLIENT}(?=[\s;&|)`\"']|$)"
    rf"|%\{{(?:bin|exe|bin-available):(?:[\w.+\-]*/)*{_CLIENT}\}}", re.MULTILINE)
_DUNE_ACTION = re.compile(r"\((?:run|system|bash|dynamic-run)\b")
_HELPER_OR_RELAY = re.compile(r"driver_helper|wal_relay|transport[-_]helper|physical[-_]relay", re.IGNORECASE)
_HELPER_DIGEST = re.compile(r"helper_digest", re.IGNORECASE)
_PATH_TOKEN = re.compile(r"(?:%\{(?:project_root|workspace_root)\})?[\w.\-/*?\[\]]*(?:\bnative\b|\bdb_pq\b)[\w.\-/*?\[\]]*")
_ROOT = re.compile(r"%\{(?:project_root|workspace_root)\}/")
_GLOB = re.compile(r"[*?\[]")


def _shebang(path):
    try:
        with open(path, "rb") as handle:
            return handle.read(2) == b"#!"
    except OSError:
        return False


def _languages(path, text=""):
    """Every rule set that applies: a `#!` line makes any file a script (fix round 1, M4),
    whatever its suffix, and its suffix language still applies."""
    found = {"script"} if text.startswith("#!") else set()
    if path.suffix in _C_LIKE:
        found.add("c")
    elif path.suffix in _ML:
        found.add("ml")
    elif path.suffix in _SCRIPT or path.name in _MAKEFILES or not path.suffix:
        found.add("script")
    return found or {"script"}


# Task 4 fix round 1, M4: OCaml module aliases and opens. A name bound to one of
# these modules (directly or through another alias) is resolved before matching.
_ML_NET_MODULES = {"Unix": "socket", "UnixLabels": "socket", "Eio.Net": "socket", "Eio_unix.Net": "socket",
                   "Cohttp_eio": "http", "Cohttp_eio.Client": "client"}
_ML_ALIAS = re.compile(r"\bmodule\s+([A-Z][\w']*)\s*=\s*([A-Z][\w']*(?:\.[A-Z][\w']*)*)")
_ML_OPEN = r"(?:\b(?:open!?|include)\s+{m}\b|\blet\s+open!?\s+{m}\s+in\b|\b{m}\.\()"
_ML_BARE_CONNECT = re.compile(r"(?<![\w.'])(?:connect|open_connection)\b")
_ML_BARE_CLIENT = re.compile(r"(?<![\w.'])Client\.")
# A network client named at the start of an OCaml or C string literal: Sys.command,
# Unix.execv, Unix.create_process, execlp, system and the like.
_LITERAL_CLIENT = re.compile(rf"\"(?:[\w.+\-]*/)*{_CLIENT}(?=[\s\"])")


def _ml_module_kinds(text):
    """{module path or alias: kind} for the network modules and every alias of them."""
    kinds = dict(_ML_NET_MODULES)
    aliases = _ML_ALIAS.findall(text)
    changed = True
    while changed:
        changed = False
        for name, target in aliases:
            kind = kinds.get(target)
            if kind is None and "." in target and target.split(".", 1)[0] in kinds:
                head, rest = target.split(".", 1)
                kind = "client" if kinds[head] == "http" and rest == "Client" else None
            if kind is not None and kinds.get(name) != kind:
                kinds[name] = kind
                changed = True
    return kinds


def _ml_resolved_connect(text):
    """True when an alias or an open of a network module reaches connect or Cohttp's Client."""
    for module, kind in _ml_module_kinds(text).items():
        quoted = re.escape(module)
        opened = re.search(_ML_OPEN.format(m=quoted), text) is not None
        if kind == "socket":
            if module not in _ML_NET_MODULES and re.search(rf"\b{quoted}\.(?:connect|open_connection)\b", text):
                return True
            if opened and _ML_BARE_CONNECT.search(text):
                return True
        elif kind == "http":
            if re.search(rf"\b{quoted}\.Client\b", text) or (opened and _ML_BARE_CLIENT.search(text)):
                return True
        elif kind == "client" and module not in _ML_NET_MODULES and re.search(rf"\b{quoted}\.", text):
            return True
    return False


def _dune_actions(text):
    """The text of every (run ...), (system ...) and (bash ...) form in a dune file."""
    forms = []
    for found in _DUNE_ACTION.finditer(text):
        depth, end = 0, len(text)
        for index in range(found.start(), len(text)):
            if text[index] == "(":
                depth += 1
            elif text[index] == ")":
                depth -= 1
                if depth == 0:
                    end = index + 1
                    break
        forms.append(text[found.start():end])
    return forms


def lib_sources(lib):
    """(path relative to lib, text) for every source, dune file, make file and `#!` script under `lib`.

    Hidden directories are scanned too; only a `_build` directory is skipped. A file
    that starts with `#!` is scanned whatever its suffix.
    """
    for path in sorted(lib.rglob("*")):
        relative = path.relative_to(lib)
        if any(part == "_build" for part in relative.parts) or not path.is_file():
            continue
        if path.suffix in _SCANNED or path.name in _DUNE_FILES | _MAKEFILES or _shebang(path):
            yield relative, path.read_text(errors="replace")


def connects_tcp(relative, text):
    if relative.name in _DUNE_FILES:
        return any(_SHELL_CLIENT.search(form) for form in _dune_actions(text))
    if _TCP_ALONE.search(text):
        return True
    for language in _languages(relative, text):
        if _TCP_ALONE_BY_LANGUAGE[language].search(text):
            return True
        if language == "script" and _SHELL_CLIENT.search(text):
            return True
        if language in ("ml", "c") and _LITERAL_CLIENT.search(text):
            return True
        if language == "ml" and _ml_resolved_connect(text):
            return True
        connect, inet = _CONNECT[language]
        if connect.search(text) and inet.search(text):
            return True
    return False


def _native_target(directory, token):
    """The lib-relative target of a path token, or None when it is outside lib.

    Root-anchored (%{project_root}, %{workspace_root}) and absolute paths are cut at
    their `lib/` component.
    """
    rooted = _ROOT.sub("/", token)
    if rooted.startswith("/"):
        parts = rooted.split("/")
        if "lib" not in parts:
            return None
        return os.path.normpath("/".join(parts[len(parts) - 1 - parts[::-1].index("lib") + 1:]) or ".")
    return os.path.normpath(os.path.join(directory, rooted))


def _reaches_native(target, token):
    """True when a path names lib/db_pq/native, a glob over lib/db_pq, or all of lib/db_pq."""
    if target is not None:
        if target == NATIVE_DIR or target.startswith(NATIVE_DIR + "/"):
            return True
        if target == "db_pq":
            return True
        if target.startswith("db_pq/") and _GLOB.search(target.split("/")[1]):
            return True
    # Include-path forms (<db_pq/native/x.h>) resolve against -I directories.
    return re.search(r"(?:^|/)db_pq/native(?:/|$)", token) is not None


def native_path_findings(relative, text):
    name = relative.as_posix()
    allowed = NATIVE_REFERENCE_OWNERS.get(name)
    found, named = [], set()
    for token in _PATH_TOKEN.findall(text):
        if "/" not in token:
            continue
        target = _native_target(relative.parent.as_posix(), token)
        if not _reaches_native(target, token):
            continue
        base = os.path.basename(target or token)
        if allowed is not None and base in allowed and target == f"{NATIVE_DIR}/{base}" and not _GLOB.search(token):
            named.add(base)
            continue
        found.append(f"lib/{name}: native-path {token}")
    return found, named


def tcp_boundary_violations(lib):
    """Findings for sources under `lib` that cross the database TCP boundary."""
    found, seen, named = [], {}, {}
    for relative, text in lib_sources(lib):
        name = relative.as_posix()
        seen[name] = text
        if connects_tcp(relative, text) and name not in TCP_CONNECT_OWNERS:
            found.append(f"lib/{name}: tcp-connect")
        if name == NATIVE_DIR or name.startswith(NATIVE_DIR + "/"):
            continue
        if _HELPER_OR_RELAY.search(text) and name not in RELAY_NAME_OWNERS:
            found.append(f"lib/{name}: helper-or-relay-reference")
        if (_HELPER_DIGEST.search(text) and name not in HELPER_DIGEST_OWNERS
                and not name.startswith(HELPER_DIGEST_DIR + "/")):
            found.append(f"lib/{name}: helper-or-relay-reference")
        paths, named[name] = native_path_findings(relative, text)
        found.extend(paths)
    for name in TCP_CONNECT_OWNERS:
        if name not in seen or not connects_tcp(pathlib.PurePosixPath(name), seen[name]):
            found.append(f"lib/{name}: stale-connect-owner")
    for name, files in NATIVE_REFERENCE_OWNERS.items():
        if name not in seen or named.get(name, set()) != files:
            found.append(f"lib/{name}: stale-reference-owner")
    for name in RELAY_NAME_OWNERS:
        if name not in seen or not _HELPER_OR_RELAY.search(seen[name]):
            found.append(f"lib/{name}: stale-relay-owner")
    for name in HELPER_DIGEST_OWNERS:
        if name not in seen or not _HELPER_DIGEST.search(seen[name]):
            found.append(f"lib/{name}: stale-helper-digest-owner")
    return sorted(set(found), key=found.index)


def source_lib():
    return pathlib.Path(os.environ.get("DUNE_SOURCEROOT") or pathlib.Path(__file__).resolve().parents[1]) / "lib"


class TcpBoundaryTests(unittest.TestCase):
    def test_lib_has_no_tcp_connect_outside_the_inventory(self):
        lib = source_lib()
        self.assertTrue((lib / "db" / "postgres.ml").is_file(), lib)
        self.assertEqual(tcp_boundary_violations(lib), [])

    def planted(self, files):
        with tempfile.TemporaryDirectory(prefix="framework-tcp-boundary-") as directory:
            lib = pathlib.Path(directory) / "lib"
            owners = {
                "db_pq/native/driver_helper.c": "int r = socket(AF_INET, SOCK_STREAM, 0); connect(r, a, n);\n",
                "db_pq/native/wal_relay.c": "struct sockaddr_in a; connect(fd, (void *)&a, sizeof a);\n",
                "testing/http/framework_test_http.ml": "let f = Eio.Net.connect ~sw net (`Tcp (loopback, port))\n",
                "db_pq/dune": "(rule (action (cat %{dep:native/helper_digest.ml})))\n",
                "wal_receiver_startup/dune": "(copy_files ../db_pq/native/wal_relay_digest.ml)\n",
                "wal_receiver_startup/framework_wal_receiver_startup.ml": "let digest = Wal_relay_digest.value\n",
                "db_pq_server/dune": "(copy_files ../db_pq/native/cert_policy.h)\n",
                "http_pq/dune": "(rule (targets helper_digest.ml) (deps ../db_pq/native/cert_policy.h native/server.c))\n",
                "http_pq/framework_http_pq_bootstrap.ml": "let ok actual = actual = Helper_digest.sha256\n",
                "http_pq/native/build_helper.py": "Path(\"helper_digest.ml\").write_text(text)\n",
                "outbound_pq/native/client.c": "struct sockaddr_in a; connect(fd, (void *)&a, sizeof a);\n",
                "outbound_pq/dune":
                    "(rule (targets outbound_helper_digest.ml) (deps ../db_pq/native/cert_policy.h native/client.c))\n",
                "outbound_pq/native/build_helper.py": "Path(\"outbound_helper_digest.ml\").write_text(text)\n",
                "outbound_pq/framework_outbound_bootstrap.ml": "let expected = Outbound_helper_digest.sha256\n",
            }
            for name, text in {**owners, **files}.items():
                path = lib / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            return tcp_boundary_violations(lib)

    def test_inventory_alone_is_clean(self):
        self.assertEqual(self.planted({}), [])

    def test_planted_violations_are_detected(self):
        cases = [
            ("db/tcp.c", "int s = socket(AF_INET, SOCK_STREAM, 0);\nconnect(s, (struct sockaddr *)&a, n);\n",
             "lib/db/tcp.c: tcp-connect"),
            ("db/tcp6.c", "struct sockaddr_in6 a;\nint r = connect (s, (void *)&a, sizeof a);\n",
             "lib/db/tcp6.c: tcp-connect"),
            ("db/bio.c", "BIO *b = BIO_new_connect(\"127.0.0.1:5432\");\n", "lib/db/bio.c: tcp-connect"),
            ("db_pq/native/generation.c", "getaddrinfo(h, p, 0, &r); connect(s, r->ai_addr, r->ai_addrlen);\n",
             "lib/db_pq/native/generation.c: tcp-connect"),
            ("db/client.ml", "let c s = Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, 5432))\n",
             "lib/db/client.ml: tcp-connect"),
            ("db/eio_client.ml", "module N = Eio.Net\nlet c ~sw net = N.connect ~sw net (`Tcp (ip, 5432))\n",
             "lib/db/eio_client.ml: tcp-connect"),
            ("db/channel.ml", "let c a = Unix.open_connection (Unix.ADDR_INET (a, 5432))\n",
             "lib/db/channel.ml: tcp-connect"),
            ("migrate/probe.py", "import socket\nsocket.create_connection((\"127.0.0.1\", 5432))\n",
             "lib/migrate/probe.py: tcp-connect"),
            ("migrate/probe.sh", "exec 3<>/dev/tcp/127.0.0.1/5432\n", "lib/migrate/probe.sh: tcp-connect"),
            ("db/dune", "(library (name x) (foreign_stubs (language c) (names driver_helper)))\n",
             "lib/db/dune: helper-or-relay-reference"),
            ("db/dune", "(copy_files ../db_pq/native/*.c)\n", "lib/db/dune: native-path ../db_pq/native/*.c"),
            ("db/dune", "(library (name x) (foreign_stubs (language c) (include_dirs ../db_pq/native)))\n",
             "lib/db/dune: native-path ../db_pq/native"),
            ("db/stub.c", "#include \"../db_pq/native/wal_stream.h\"\n",
             "lib/db/stub.c: native-path ../db_pq/native/wal_stream.h"),
            ("db_pq_server/dune", "(copy_files ../db_pq/native/driver_helper.c)\n",
             "lib/db_pq_server/dune: native-path ../db_pq/native/driver_helper.c"),
            ("db_pq_server/dune", "(library (name s) (foreign_stubs (language c) (names wal_relay)))\n",
             "lib/db_pq_server/dune: helper-or-relay-reference"),
            ("db/run.ml", "let helper = \"framework-pq-transport-helper\"\n", "lib/db/run.ml: helper-or-relay-reference"),
            ("wal_receiver_startup/dune", "(copy_files ../db_pq/native/wal_relay.c)\n",
             "lib/wal_receiver_startup/dune: native-path ../db_pq/native/wal_relay.c"),
        ]
        for name, text, expected in cases:
            with self.subTest(name=name, text=text):
                self.assertIn(expected, self.planted({name: text}))

    def test_tcp_by_default_forms_are_detected_alone(self):
        # Task 2 review, Important 1: these connect over TCP with no AF_INET,
        # ADDR_INET or `Tcp word nearby, so the co-occurrence rule missed them.
        cases = [
            ("db/with_tcp.ml", "let c net f = Eio.Net.with_tcp_connect ~host:h ~service:\"5432\" net f\n"),
            ("db/sys.c", "long r = syscall(SYS_connect, s, a, n);\n"),
            ("db/sys_asm.S", "  mov x8, #SYS_connect\n  svc #0\n"),
            ("db/create.in", "s = socket.create_connection((h, p))\n"),
            ("db/devtcp.in", "exec 3<>/dev/tcp/$h/5432\n"),
            ("db/cohttp.ml", "let get ~sw client uri = Cohttp_eio.Client.get client ~sw uri\n"),
            ("db/cohttp_alias.ml", "module C = Cohttp_eio.Client\nlet get ~sw c u = C.get c ~sw u\n"),
            ("migrate/http.py", "import http.client\nc = http.client.HTTPConnection(host, 5432)\nc.request(\"GET\", \"/\")\n"),
            ("migrate/fetch.py", "from urllib.request import urlopen\nurlopen(url).read()\n"),
            ("migrate/plain.py", "import socket\ns = socket.socket()\ns.connect((host, port))\n"),
            ("migrate/psql.sh", "psql \"host=127.0.0.1 dbname=app\" -c 'select 1'\n"),
            ("migrate/nc.sh", "nc 127.0.0.1 5432 </dev/null\n"),
            ("migrate/curl.sh", "out=$(curl -fsS https://example.invalid/)\n"),
            ("migrate/argv.py", "subprocess.run([\"psql\", \"-h\", host, \"-c\", sql], check=True)\n"),
            ("migrate/bin/probe", "#!/bin/sh\nexec 3<>/dev/tcp/$1/5432\n"),
            ("migrate/bin/fetch", "#!/usr/bin/env python3\nimport urllib.request\nurllib.request.urlopen(u)\n"),
            ("db/stub.cc", "int s = socket(AF_INET, SOCK_STREAM, 0); connect(s, a, n);\n"),
            ("db/stub.cpp", "int s = ::socket(AF_INET6, SOCK_STREAM, 0); ::connect(s, a, n);\n"),
            ("db/stub.m", "int s = socket(PF_INET, SOCK_STREAM, 0); connect(s, a, n);\n"),
            ("db/.hidden/tcp.c", "int s = socket(AF_INET, SOCK_STREAM, 0); connect(s, a, n);\n"),
            (".hidden/tcp.ml", "let c s = Unix.connect s (Unix.ADDR_INET (a, 5432))\n"),
        ]
        for name, text in cases:
            with self.subTest(name=name):
                self.assertIn(f"lib/{name}: tcp-connect", self.planted({name: text}))

    def test_connect_forms_and_clients_are_detected_alone(self):
        # Task 3 review, Minor 1 and 2: connect primitives that need no inet word
        # nearby, numeric and dynamic connect forms, Python client libraries,
        # subprocess clients, absolute client paths, more PostgreSQL clients and
        # shell dialects, `#!` files with any suffix, and dune actions.
        cases = [
            ("db/eio_alone.ml", "let c ~sw net addr = Eio.Net.connect ~sw net addr\n"),
            ("db/unix_alone.ml", "let c s a = Unix.connect s a\n"),
            ("db/channel_alone.ml", "let c a = Unix.open_connection a\n"),
            ("db/cohttp_make.ml", "let c net = Cohttp_eio.Client.make ~https:None net\n"),
            ("db/external.ml", "external raw : Unix.file_descr -> string -> int = \"connect\"\n"),
            ("db/external_multi.ml", "external raw :\n  int ->\n  int\n  = \"caml_unix_connect\"\n"),
            ("db/num.c", "long r = syscall(203, s, a, n);\n"),
            ("db/num_hex.c", "long r = syscall (0xcb, s, a, n);\n"),
            ("db/dl.c", "int (*f)(int, const void *, int) = dlsym(RTLD_DEFAULT, \"connect\");\n"),
            ("migrate/numeric.py", "import socket\ns = socket.socket(2, 1)\ns.connect((h, p))\n"),
            ("migrate/from_socket.py", "from socket import socket\ns = socket()\ns.connect((h, p))\n"),
            ("migrate/aio.py", "import asyncio\nasync def f():\n    r, w = await asyncio.open_connection(h, 5432)\n"),
            ("migrate/req.py", "import requests\nrequests.get(u)\n"),
            ("migrate/req_from.py", "from requests import Session\nSession().get(u)\n"),
            ("migrate/sub_psql.py", "import subprocess\nsubprocess.run(\"psql -h db -c 'select 1'\", shell=True)\n"),
            ("migrate/sub_nc.py", "import subprocess\nsubprocess.check_call(['/usr/bin/nc', h, '5432'])\n"),
            ("migrate/sub_curl.py", "import subprocess\nsubprocess.Popen(\"curl -s \" + url, shell=True)\n"),
            ("migrate/abs.sh", "/usr/bin/psql -h \"$h\" -c 'select 1'\n"),
            ("migrate/dump.sh", "pg_dump -h db app > out.sql\n"),
            ("migrate/restore.sh", "pg_restore -h db -d app in.dump\n"),
            ("migrate/base.sh", "pg_basebackup -h db -D /tmp/b\n"),
            ("migrate/run.bash", "curl -fsS \"$u\"\n"),
            ("migrate/run.zsh", "nc \"$h\" 5432\n"),
            ("migrate/run.pl", "use IO::Socket::INET;\nmy $s = IO::Socket::INET->new(PeerAddr => $h);\n"),
            ("migrate/system.pl", "system(\"psql -h $h -c 'select 1'\");\n"),
            ("migrate/tool.txt", "#!/bin/sh\nnc \"$1\" 5432\n"),
            ("migrate/tool.cfg", "#!/usr/bin/env python3\nimport socket\nsocket.create_connection((h, 5432))\n"),
            ("db/dune", "(rule (alias probe) (action (run psql -h db -c x)))\n"),
            ("db/dune", "(rule (alias probe) (action (system \"curl -fsS https://example.invalid/\")))\n"),
            ("db/dune", "(rule (alias probe) (action (bash \"nc db 5432 </dev/null\")))\n"),
            ("db/dune", "(rule (alias probe) (action (run %{bin:pg_dump} -h db app)))\n"),
            ("db/dune", "(rule (alias probe) (action (progn (run /usr/bin/curl -s x))))\n"),
        ]
        for name, text in cases:
            with self.subTest(name=name, text=text):
                self.assertIn(f"lib/{name}: tcp-connect", self.planted({name: text}))

    def test_resolved_aliases_opens_and_more_languages_are_detected(self):
        # Task 4 fix round 1, M4: module aliases and opens in OCaml, numeric families
        # in C, aliased Python socket modules and database drivers, client names in
        # OCaml and C string literals, dune dynamic-run and dune.inc, Ruby, JavaScript,
        # awk and make files, and a `#!` line ahead of any suffix (.ml, .mll, .in, .c).
        cases = [
            ("db/alias.ml", "module U = Unix\nlet c s a = U.connect s a\n"),
            ("db/alias_labels.ml", "module U = UnixLabels\nlet c s a = U.connect s ~addr:a\n"),
            ("db/labels.ml", "let c s a = UnixLabels.connect s ~addr:a\n"),
            ("db/alias_eio.ml", "module N = Eio.Net\nlet c ~sw net a = N.connect ~sw net a\n"),
            ("db/alias_chain.ml", "module N = Eio.Net\nmodule M = N\nlet c ~sw net a = M.connect ~sw net a\n"),
            ("db/open_unix.ml", "open Unix\nlet c s a = connect s a\n"),
            ("db/open_bang.ml", "open! Unix\nlet c a = open_connection a\n"),
            ("db/let_open.ml", "let c s a = let open Unix in connect s a\n"),
            ("db/local_open.ml", "let c s a = Unix.(connect s a)\n"),
            ("db/open_eio.ml", "open Eio.Net\nlet c ~sw net a = connect ~sw net a\n"),
            ("db/open_alias.ml", "module U = Unix\nopen U\nlet c s a = connect s a\n"),
            ("db/include.ml", "include Unix\nlet c s a = connect s a\n"),
            ("db/open_cohttp.ml", "open Cohttp_eio\nlet get ~sw c u = Client.get c ~sw u\n"),
            ("db/alias_cohttp.ml", "module H = Cohttp_eio\nlet get ~sw c u = H.Client.get c ~sw u\n"),
            ("db/command.ml", "let () = ignore (Sys.command \"psql -h db -c 'select 1'\")\n"),
            ("db/execv.ml", "let () = Unix.execv \"/usr/bin/psql\" [| \"psql\"; \"-h\"; \"db\" |]\n"),
            ("db/process.ml", "let p = Unix.create_process \"nc\" [| \"nc\"; h; \"5432\" |] i o e\n"),
            ("db/numeric.c", "int s = socket(2, 1, 0);\nconnect(s, (void *)&a, sizeof a);\n"),
            ("db/numeric6.c", "int s = socket (10, SOCK_STREAM, 0); connect(s, a, n);\n"),
            ("db/exec.c", "execlp(\"psql\", \"psql\", \"-h\", h, (char *)0);\n"),
            ("db/system.c", "int r = system(\"/usr/bin/curl -s http://db/\");\n"),
            ("migrate/alias.py", "import socket as S\ns = S.socket()\ns.connect((h, p))\n"),
            ("migrate/alias_from.py", "from socket import socket as S\nS().connect((h, p))\n"),
            ("migrate/pg.py", "import psycopg2\nc = psycopg2.connect(dsn)\n"),
            ("migrate/pg3.py", "from psycopg import connect\nc = connect(dsn)\n"),
            ("migrate/apg.py", "import asyncpg\nasync def f():\n    c = await asyncpg.connect(dsn)\n"),
            ("migrate/pg8000.py", "import pg8000.native\nc = pg8000.native.Connection(u, host=h)\n"),
            ("db/dune", "(rule (alias probe) (action (dynamic-run psql -h db -c x)))\n"),
            ("db/dune.inc", "(rule (alias probe) (action (run psql -h db -c x)))\n"),
            ("migrate/probe.rb", "require 'socket'\ns = TCPSocket.new(h, 5432)\n"),
            ("migrate/http.rb", "require 'net/http'\nNet::HTTP.get(URI(u))\n"),
            ("migrate/probe.js", "const net = require('net');\nnet.connect(5432, h);\n"),
            ("migrate/probe.mjs", "import net from 'node:net';\nnet.createConnection({ port: 5432, host: h });\n"),
            ("migrate/probe.awk", "BEGIN { s = \"/inet/tcp/0/db/5432\"; print \"x\" |& s }\n"),
            ("migrate/Makefile", "probe:\n\tpsql -h db -c 'select 1'\n"),
            ("migrate/GNUmakefile", "probe:\n\tcurl -fsS http://db/\n"),
            ("migrate/rules.mk", "probe:\n\tnc db 5432\n"),
            ("db/tool.ml", "#!/bin/sh\nnc \"$1\" 5432\n"),
            ("db/tool.mll", "#!/bin/sh\npsql -h \"$1\"\n"),
            ("db/tool.in", "#!/bin/sh\ncurl -fsS \"$1\"\n"),
            ("db/tool.c", "#!/bin/sh\nnc \"$1\" 5432\n"),
        ]
        for name, text in cases:
            with self.subTest(name=name, text=text):
                self.assertIn(f"lib/{name}: tcp-connect", self.planted({name: text}))

    def test_resolved_forms_have_controls(self):
        for name, text in [
            ("db/alias_ok.ml", "module U = Unix\nlet n () = U.sleepf 0.1\n"),
            ("db/open_ok.ml", "open Unix\nlet ok st = st.st_kind = S_REG\n"),
            ("db/let_open_ok.ml", "let ok st = let open Unix in st.st_perm land 0o022 = 0\n"),
            ("db/connection.ml", "open Unix\nlet connection_limit = 3\nlet connected = true\n"),
            ("db/open_eio_ok.ml", "open Eio.Net\nlet s ~sw net a = listen ~sw ~backlog:4 net a\n"),
            ("db/message.ml", "let message = \"run psql by hand\"\nlet other = \"ncurses\"\n"),
            ("db/c_message.c", "static const char *m = \"use curl to fetch\";\n"),
            ("db/c_numeric.c", "int r = socketpair(1, 1, 0, fds);\n"),
            ("migrate/alias_ok.py", "import os as S\nS.connect = None\n"),
            ("db/dune", "(rule (targets a) (action (dynamic-run %{bin:ocaml} gen.ml)))\n"),
            ("migrate/ok.rb", "puts 'hello'\n"),
            ("migrate/ok.js", "console.log('connect later');\n"),
            ("migrate/Makefile", "all:\n\tdune build\n"),
        ]:
            with self.subTest(name=name, text=text):
                self.assertEqual(self.planted({name: text}), [])

    def test_connect_controls_are_not_findings(self):
        for name, text in [
            ("db/rename.c", "long r = syscall(SYS_renameat2, d, a, d, b, RENAME_NOREPLACE);\n"),
            ("db/legacy.c", "if (dlsym(library, legacy_symbols[i]) != NULL) return 1;\n"),
            ("db/build.py", "import subprocess\nsubprocess.run([\"cc\", \"-c\", source], check=True)\n"),
            ("db/zones.py", "subprocess.run([\"zic\", \"-b\", \"fat\", *sources], check=True)\n"),
            ("db/reply.ml", "let text = \"Too many requests\"\n"),
            ("db/dune", "(rule (targets x.ml) (action (run %{bin:ocaml} %{dep:gen.ml})))\n"),
            ("db/dune", "(rule (targets y.ml) (action (system \"cc -c y.c\")))\n"),
            ("db/dune", "(rule (targets z.ml) (action (run python3 %{dep:build_guard.py})))\n"),
            ("db/notes.txt", "Run curl or psql by hand; this file has no #! line.\n"),
        ]:
            with self.subTest(name=name, text=text):
                self.assertEqual(self.planted({name: text}), [])

    def test_native_path_evasions_are_detected(self):
        # Task 2 review, Minor 2: root-anchored, absolute, glob and include-path forms.
        cases = [
            ("db/dune", "(copy_files %{project_root}/lib/db_pq/native/profile.c)\n",
             "lib/db/dune: native-path %{project_root}/lib/db_pq/native/profile.c"),
            ("db/dune", "(copy_files %{workspace_root}/lib/db_pq/native/profile.c)\n",
             "lib/db/dune: native-path %{workspace_root}/lib/db_pq/native/profile.c"),
            ("db/dune", "(copy_files /Volumes/x/checkout/lib/db_pq/native/profile.c)\n",
             "lib/db/dune: native-path /Volumes/x/checkout/lib/db_pq/native/profile.c"),
            ("db/dune", "(copy_files ../db_pq/*/profile.c)\n", "lib/db/dune: native-path ../db_pq/*/profile.c"),
            ("db/dune", "(rule (deps (source_tree %{project_root}/lib/db_pq)) (action (progn)))\n",
             "lib/db/dune: native-path %{project_root}/lib/db_pq"),
            ("db/dune", "(copy_files /Volumes/x/checkout/lib/db_pq/*.h)\n",
             "lib/db/dune: native-path /Volumes/x/checkout/lib/db_pq/*.h"),
            ("db/dune", "(copy_files# ../db_pq/**)\n", "lib/db/dune: native-path ../db_pq/**"),
            ("db/dune", "(rule (deps (source_tree ../db_pq)) (action (progn)))\n",
             "lib/db/dune: native-path ../db_pq"),
            ("db/dune", "(rule (deps (glob_files_rec ../db_pq/*.c)) (action (progn)))\n",
             "lib/db/dune: native-path ../db_pq/*.c"),
            ("db/stub.c", "#include <db_pq/native/profile.h>\n", "lib/db/stub.c: native-path db_pq/native/profile.h"),
            ("db/stub.h", "#include \"db_pq/native/profile.h\"\n", "lib/db/stub.h: native-path db_pq/native/profile.h"),
            ("db/stub.S", "#include \"../db_pq/native/wal_stream.h\"\n",
             "lib/db/stub.S: native-path ../db_pq/native/wal_stream.h"),
            ("db/.hidden/dune", "(copy_files ../../db_pq/native/profile.c)\n",
             "lib/db/.hidden/dune: native-path ../../db_pq/native/profile.c"),
            ("db/digest.ml", "let pinned = Helper_digest.sha256\n", "lib/db/digest.ml: helper-or-relay-reference"),
            # outbound-01 Task 5: only the reviewed helper connects; the OCaml call
            # engine never opens a socket, and only lib/outbound_pq names its digest.
            ("outbound/internal/client.ml", "let f = Unix.connect fd (Unix.ADDR_INET (a, 443))\n",
             "lib/outbound/internal/client.ml: tcp-connect"),
            ("outbound/internal/client.ml", "let f ~sw net a = Eio.Net.connect ~sw net (`Tcp (a, 443))\n",
             "lib/outbound/internal/client.ml: tcp-connect"),
            ("outbound_pq/native/other.c", "struct sockaddr_in6 a; connect(fd, (void *)&a, sizeof a);\n",
             "lib/outbound_pq/native/other.c: tcp-connect"),
            ("outbound/internal/client.ml", "let pinned = Outbound_helper_digest.sha256\n",
             "lib/outbound/internal/client.ml: helper-or-relay-reference"),
            # outbound-01 Task 6: the startup library takes the digest as an
            # argument; only the bootstrap (and the test seam's caller) pins it.
            ("outbound_pq/framework_outbound_startup.ml", "let expected = Outbound_helper_digest.sha256\n",
             "lib/outbound_pq/framework_outbound_startup.ml: helper-or-relay-reference"),
            ("outbound/testing/framework_outbound_testing.ml", "let pinned = Outbound_helper_digest.sha256\n",
             "lib/outbound/testing/framework_outbound_testing.ml: helper-or-relay-reference"),
            ("outbound_pq/dune", "(rule (deps ../db_pq/native/cert_policy.h ../db_pq/native/profile.c))\n",
             "lib/outbound_pq/dune: native-path ../db_pq/native/profile.c"),
            ("db_pq_server/dune", "(copy_files ../db_pq/native/helper_digest.ml)\n",
             "lib/db_pq_server/dune: native-path ../db_pq/native/helper_digest.ml"),
        ]
        for name, text, expected in cases:
            with self.subTest(name=name, text=text):
                self.assertIn(expected, self.planted({name: text}))

    def test_controls_are_not_findings(self):
        for name, text in [
            ("db/unix.c", "struct sockaddr_un a = {.sun_family = AF_UNIX}; connect(s, (void *)&a, sizeof a);\n"),
            ("db/inet_check.c", "if (peer.sin_family != AF_INET) return 0;\n"),
            ("db/listener.ml", "let s ~sw net = Eio.Net.listen ~sw ~backlog:8 net (`Tcp (loopback, 0))\n"),
            ("db/caqti.ml", "let c ~sw stdenv uri = Caqti_eio_unix.connect ~sw ~stdenv uri\n"),
            ("http_pq/dune", "(rule (targets helper_digest.ml) (deps native/server.c ../db_pq/native/cert_policy.h))\n"),
            ("db/unix.py", "import socket\ns = socket.socket(socket.AF_UNIX)\ns.connect(path)\n"),
            ("db/words.sh", "sync() { fsync_dir \"$1\"; }\nfunc=\"$(basename \"$0\")\"\n"),
            ("db/dune", "(library (name x) (libraries framework_db_pq framework_db_pq_server))\n"),
            ("db_pq/operator_digest.ml", "let pinned = Helper_digest.value\n"),
            ("db/README", "Run curl or psql by hand; this file is not a script.\n"),
        ]:
            with self.subTest(name=name):
                self.assertEqual(self.planted({name: text}), [])

    def test_stale_inventory_is_a_finding(self):
        self.assertIn("lib/db_pq/native/wal_relay.c: stale-connect-owner",
                      self.planted({"db_pq/native/wal_relay.c": "int unused;\n"}))
        self.assertIn("lib/outbound_pq/native/client.c: stale-connect-owner",
                      self.planted({"outbound_pq/native/client.c": "int unused;\n"}))

    def test_owners_that_no_longer_name_their_target_are_stale(self):
        # Task 2 review, Minor 4: an allowlisted owner must still name its native target.
        for name, text, expected in [
            ("db_pq_server/dune", "(library (name s))\n", "lib/db_pq_server/dune: stale-reference-owner"),
            ("db_pq/dune", "(library (name d))\n", "lib/db_pq/dune: stale-reference-owner"),
            ("wal_receiver_startup/dune", "(copy_files ../db_pq/native/cert_policy.h)\n",
             "lib/wal_receiver_startup/dune: stale-reference-owner"),
            ("wal_receiver_startup/framework_wal_receiver_startup.ml", "let digest = \"\"\n",
             "lib/wal_receiver_startup/framework_wal_receiver_startup.ml: stale-relay-owner"),
            ("http_pq/framework_http_pq_bootstrap.ml", "let ok _ = true\n",
             "lib/http_pq/framework_http_pq_bootstrap.ml: stale-helper-digest-owner"),
            ("outbound_pq/dune", "(rule (deps native/client.c))\n", "lib/outbound_pq/dune: stale-reference-owner"),
            ("outbound_pq/native/build_helper.py", "pass\n",
             "lib/outbound_pq/native/build_helper.py: stale-helper-digest-owner"),
            ("outbound_pq/framework_outbound_bootstrap.ml", "let with_started _ _ _ _ = ()\n",
             "lib/outbound_pq/framework_outbound_bootstrap.ml: stale-helper-digest-owner"),
        ]:
            with self.subTest(name=name):
                self.assertIn(expected, self.planted({name: text}))


if __name__ == "__main__":
    unittest.main()
