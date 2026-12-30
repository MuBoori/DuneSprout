type t = Ambient | Declared of string list | Granted of { endpoints : string list; expires_ms : int64 }

let ambient = Ambient

let admits scope ~environment ~now_ms endpoint =
  let module C = Framework_core.Configuration in
  let name = Endpoint.name endpoint in
  match environment, scope with
  | (C.Development | C.Test), Ambient -> Ok ()
  | C.Production, (Ambient | Declared _) -> Error Error.Grant_required
  | (C.Development | C.Test), Declared names -> if List.mem name names then Ok () else Error Error.Grant_refused
  | (C.Development | C.Test | C.Production), Granted { endpoints; expires_ms } ->
      if Int64.compare now_ms expires_ms >= 0 || not (List.mem name endpoints) then Error Error.Grant_refused
      else Ok ()

module Privileged = struct
  let declared names = Declared names
  let granted ~endpoints ~expires_ms = Granted { endpoints; expires_ms }
end
