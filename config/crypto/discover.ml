module C = Configurator.V1

let append = Filename.concat

let present path = Sys.file_exists path && not (Sys.is_directory path)

let absolute path =
  if Filename.is_relative path then
    let source = Option.value ~default:(Sys.getcwd ()) (Sys.getenv_opt "DUNE_SOURCEROOT") in
    append source path
  else path

let file_sha256 path =
  In_channel.with_open_bin path (fun input ->
    let buffer = Bytes.create 65536 in
    let rec read state =
      let length = In_channel.input input buffer 0 (Bytes.length buffer) in
      if length = 0 then Digestif.SHA256.(to_hex (get state))
      else read (Digestif.SHA256.feed_bytes state ~len:length buffer)
    in
    read Digestif.SHA256.empty)

let with_temp suffix f =
  let path = Filename.temp_file "framework-crypto-" suffix in
  Fun.protect ~finally:(fun () -> if Sys.file_exists path then Sys.remove path) (fun () -> f path)

let run ~env ~stdout command args =
  let argv = Array.of_list (command :: args) in
  let pid = Unix.create_process_env command argv env Unix.stdin stdout Unix.stderr in
  let rec wait () =
    match Unix.waitpid [] pid with
    | _, status -> status = Unix.WEXITED 0
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait () in
  wait ()

let query ~env command args =
  with_temp ".out" (fun path ->
    let ok = Out_channel.with_open_bin path (fun output ->
      run ~env ~stdout:(Unix.descr_of_out_channel output) command args) in
    if ok then Some (String.trim (In_channel.with_open_bin path In_channel.input_all)) else None)

let query_in_directory dir ~env command args =
  let current = Sys.getcwd () in
  let command = if Filename.is_relative command then append current command else command in
  Unix.chdir dir;
  Fun.protect ~finally:(fun () -> Unix.chdir current) (fun () -> query ~env command args)

(* Dune supplies its compiler and flags as separate arguments. Keep filesystem
   paths in that vector rather than passing them through a shell command. *)
let probe compiler ~c_flags ~link_flags code =
  match compiler with
  | [] -> C.die "Dune did not supply a C compiler for framework-crypto"
  | command :: args ->
    with_temp ".c" (fun source ->
      with_temp ".exe" (fun executable ->
        Out_channel.with_open_bin source (fun output -> output_string output code);
        run ~env:(Unix.environment ()) ~stdout:Unix.stdout command
          (args @ c_flags @ ["-o"; executable; source] @ link_flags)))

let required () =
  C.die "framework-crypto requires OpenSSL 3.5.10+ds.1 built with no-deprecated no-engine no-legacy. Set FRAMEWORK_OPENSSL_PREFIX to a qualified shared-library install."

let check_headers includedir =
  let openssl = append includedir "openssl" in
  if not (present (append openssl "opensslv.h") && present (append openssl "configuration.h"))
  then required ()

let check_shared libdir =
  if not (List.exists (fun name -> present (append libdir name))
    ["libcrypto.dylib"; "libcrypto.so"])
  then required ()

let check_modules modulesdir =
  if Sys.file_exists modulesdir && Sys.is_directory modulesdir
    && Array.exists (String.starts_with ~prefix:"legacy.") (Sys.readdir modulesdir)
  then required ()

let library_paths ~system dir =
  if system <> "macosx" && String.contains dir ':' then
    C.die "framework-crypto cannot use ':' in an ELF library search directory: %S" dir;
  ["-L" ^ dir; "-Xlinker"; "-rpath"; "-Xlinker"; dir]

let from_prefix prefix =
  let prefix = absolute prefix in
  let libdir = List.find_opt (fun dir ->
    let dir = append prefix dir in
    List.exists (fun name -> present (append dir name)) ["libcrypto.dylib"; "libcrypto.so"])
    ["lib"; "lib64"] |> Option.value ~default:"lib" |> append prefix in
  let includedir = append prefix "include" in
  check_headers includedir;
  check_shared libdir;
  check_modules (append libdir "ossl-modules");
  ["-I" ^ includedir], libdir

let from_pkg_config c =
  let name = Option.value ~default:"pkg-config" (Sys.getenv_opt "PKG_CONFIG") in
  match C.which c name with
  | None -> required ()
  | Some pkg ->
    let env = Unix.environment () in
    let variable name = query ~env pkg ["--variable=" ^ name; "libcrypto"] in
    match variable "includedir", variable "libdir", variable "modulesdir" with
    | Some includedir, Some libdir, Some modulesdir
      when includedir <> "" && libdir <> "" && modulesdir <> "" ->
      check_headers includedir;
      check_shared libdir;
      check_modules modulesdir;
      ["-I" ^ includedir], libdir
    | _ -> required ()

let argon2_required () =
  C.die "framework-crypto requires the source-qualified Argon2 20190702 shared library. Run scripts/provision_native.py (or --argon2-only) or set FRAMEWORK_ARGON2_PREFIX to that qualified install."

let argon2_from_prefix c compiler system =
  let prefix =
    match Sys.getenv_opt "FRAMEWORK_ARGON2_PREFIX" with
    | Some prefix when prefix <> "" -> absolute prefix
    | _ -> absolute ".postgres/argon2" in
  let includedir, libdir = append prefix "include", append prefix "lib" in
  let linker, abi = if system = "macosx" then "libargon2.dylib", "libargon2.1.dylib"
    else "libargon2.so", "libargon2.so.1" in
  let alias, image = append libdir linker, append libdir abi in
  let pkg_dir = append libdir "pkgconfig" in
  let metadata = append pkg_dir "libargon2.pc" in
  if not (List.for_all present [append includedir "argon2.h"; metadata; alias; image])
    || Unix.realpath alias <> Unix.realpath image
  then argon2_required ();
  let pkg_config = match C.which c "pkg-config" with
    | Some path -> path | None -> argon2_required () in
  let env =
    Unix.environment () |> Array.to_list
    |> List.filter (fun binding -> not (String.starts_with ~prefix:"PKG_CONFIG_" binding))
    |> fun inherited -> Array.of_list ("PKG_CONFIG_LIBDIR=." :: inherited) in
  if query_in_directory pkg_dir ~env pkg_config ["--modversion"; "libargon2"] <> Some "20190702"
  then argon2_required ();
  let c_flags = ["-I" ^ includedir] in
  let link_flags = library_paths ~system libdir @ ["-largon2"] in
  if not (probe compiler ~c_flags ~link_flags {|
#include <argon2.h>

_Static_assert(ARGON2_VERSION_13 == 0x13, "unsupported Argon2 profile");
int main(void) {
    return argon2_ctx(0, Argon2_id) == ARGON2_OK;
}
|}) then argon2_required ();
  c_flags, libdir, Unix.realpath image

let archive_option arg =
  (* Keep literal dollars out of OCaml's archive-origin substitution. *)
  String.split_on_char '$' arg |> List.map Filename.quote |> String.concat "'$'"

let configure compiler c =
  let local = absolute ".postgres/openssl" in
  let c_flags, libdir =
    match Sys.getenv_opt "FRAMEWORK_OPENSSL_PREFIX" with
    | Some prefix when prefix <> "" -> from_prefix prefix
    | _ when Sys.file_exists local -> from_prefix local
    | _ -> from_pkg_config c in
  let system = C.ocaml_config_var_exn c "system" in
  let system_libs = if system = "macosx" then [] else ["-ldl"; "-lpthread"] in
  let link_flags = library_paths ~system libdir @ ["-lcrypto"] @ system_libs in
  if not (probe compiler ~c_flags ~link_flags {|
#include <openssl/crypto.h>
#include <openssl/rand.h>

#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error unsupported OpenSSL version
#endif
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, "3.5.10+ds.1") == 0,
               "missing OpenSSL backports");
#if !defined(OPENSSL_NO_DEPRECATED) || !defined(OPENSSL_NO_ENGINE)
#error unqualified OpenSSL configuration
#endif
int main(void) {
    return OpenSSL_version_num() == 0 || RAND_priv_bytes_ex(NULL, NULL, 0, 256);
}
|}) then required ();
  let name = if system = "macosx" then "libcrypto.dylib" else "libcrypto.so" in
  let path = Unix.realpath (append libdir name) in
  let sha256 = file_sha256 path in
  let argon_c_flags, argon_libdir, argon_path = argon2_from_prefix c compiler system in
  let argon_sha256 = file_sha256 argon_path in
  Out_channel.with_open_bin "crypto_artifact.path" (fun output -> output_string output path);
  Out_channel.with_open_bin "argon2_artifact.path" (fun output -> output_string output argon_path);
  Out_channel.with_open_text "crypto_artifact.ml" (fun output ->
    Printf.fprintf output "let path = %S\nlet sha256 = %S\nlet argon2_path = %S\nlet argon2_sha256 = %S\n"
      path sha256 argon_path argon_sha256);
  C.Flags.write_sexp "crypto_c_flags.sexp" (argon_c_flags @ c_flags);
  let paths = library_paths ~system libdir @ library_paths ~system argon_libdir in
  let dependencies = ["-lcrypto"; "-largon2"] @ system_libs in
  (* OCaml splits each -cclib value into words. Path flags belong in -ccopt,
     where one quoted shell fragment preserves the original compiler arg. *)
  let archive_flags =
    List.concat_map (fun arg -> ["-ccopt"; archive_option arg]) paths
    @ List.concat_map (fun arg -> ["-cclib"; arg]) dependencies in
  C.Flags.write_lines "crypto_archive_link_flags" (List.map String.escaped archive_flags);
  Out_channel.with_open_bin "crypto_stub_link_flags.args0" (fun output ->
    List.iter (fun arg ->
      Printf.fprintf output "-ldopt\000%s\000" (Filename.quote arg)) (paths @ dependencies))

let () =
  let compiler = ref [] in
  let args = ["--", Arg.Rest (fun arg -> compiler := arg :: !compiler), "C compiler and arguments"] in
  C.main ~args ~name:"framework-crypto" (fun c -> configure (List.rev !compiler) c)
