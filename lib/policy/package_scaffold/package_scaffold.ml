type t = {name:string; package:string; unit_name:string}
type publication_error = Workspace_tree.error = Unsafe_parent | Exists | Interrupted | Unavailable

let marker = ".framework-package-generated"
let name plan = plan.name
let package plan = plan.package
let module_name plan = String.capitalize_ascii plan.unit_name
let version _ = "0.1.0"

let plan ~name =
  let length = String.length name in
  let letter = function 'a'..'z' -> true | _ -> false in
  let slug = function 'a'..'z' | '0'..'9' | '-' -> true | _ -> false in
  if length < 1 || length > 40 || not (letter name.[0] && String.for_all slug name) ||
     List.exists ((=) "") (String.split_on_char '-' name) then Error ()
  else Ok {name; package="fw-ext-" ^ name;
           unit_name="fw_ext_" ^ String.map (function '-' -> '_' | char -> char) name}

let files plan =
  let pkg = package plan and unit_name = plan.unit_name and version = version plan in
  let readme = Printf.sprintf {|# %s

This package exports the pure `%s.heading` helper. It accepts text and
returns a typed heading. The application uses the framework view renderer
to escape that text.

Review the source, the pinned framework-view dependency, and the
application's policy inventory. Build or install the package using the
reviewed local framework dependencies. Register it explicitly as a
dependency of a reviewed view library. Keep the application's build checks
enabled and add only the package's reviewed public compiler artifacts to
its view library's allowed modules.

The scaffold creates no routes, commands, migrations, grants, or services.
The application decides where to use the helper.

This project requires the generated completion marker. Retain the marker in
source archives. If scaffolding was interrupted, inspect the retained tree
against a fresh preview. Generate to a fresh name if publication cannot be
confirmed. Do not add the marker to an incomplete package.
|} pkg (module_name plan) in
  let root = Printf.sprintf "(lang dune 3.20)\n(name %s)\n(version %s)\n(implicit_transitive_deps false)\n" pkg version in
  let opam = Printf.sprintf {|opam-version: "2.0"
synopsis: "Pure view extension for the OCaml framework"
version: %S
authors: ["Package contributors"]
maintainer: "Package contributors"
build: [["dune" "build" "-p" name "-j" jobs]]
depends: ["ocaml" {= "5.5.2"} "dune" {>= "3.20"} "framework-view" {= "0.1.0~dev"}]
|} version in
  let dune = Printf.sprintf {|(rule
 (target %s.ml)
 (deps ../%s)
 (action (copy %%{dep:heading.ml.in} %%{target})))

(library
 (name %s)
 (public_name %s)
 (modules %s)
 (libraries framework-view))
|} unit_name marker unit_name pkg unit_name in
  [
    marker, "";
    "README.md", readme;
    "dune-project", root;
    pkg ^ ".opam", opam;
    "lib/dune", dune;
    "lib/" ^ unit_name ^ ".mli", "val heading : string -> Framework_view.View.block\n";
    "lib/heading.ml.in", {|let heading text =
  let module View = Framework_view.View in
  View.h1 [View.text text]
|};
  ] |> List.sort (fun (left,_) (right,_) -> String.compare left right)

let publish plan = Workspace_tree.publish ~name:plan.package ~marker (files plan)
