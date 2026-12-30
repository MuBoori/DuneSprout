module Internal = Framework_process_internal
module Privileged = Internal.Scope.Privileged

type refusal = Program_not_declared

let select ~declared names =
  let known = List.map (fun (Internal.Program.Program program) -> (Internal.Program.declaration program).name)
      (Internal.Registry.programs declared) in
  if List.for_all (fun name -> List.mem name known) names then Ok (List.sort_uniq String.compare names)
  else Error Program_not_declared

let development ~programs = Privileged.declared programs

let production (unsigned : Framework_grant.unsigned) ~programs =
  let programs = match unsigned.grant_class with
    | Framework_grant.External -> programs
    | Framework_grant.Read | Framework_grant.Write | Framework_grant.Migration -> [] in
  Privileged.granted ~programs ~expires_ms:unsigned.expires_ms
