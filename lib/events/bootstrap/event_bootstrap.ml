module D = Queue_declaration
module Public = Framework_events

type 'a event = 'a D.job
type subscriber = { name : string; version : int; slot : int; order : int }
type description = {
  name : string; version : int; codes : string list; max_bytes : int; subscribers : subscriber list;
}
type 'a listener = { event : 'a event; spec : subscriber; witness : 'a D.job }
type declaration = Event : 'a event -> declaration
type subscription = Listener : 'a listener -> subscription
type decision = Framework_events.decision = Accept | Refuse
type binding = Bind : 'a listener * ('a -> decision) -> binding
type registry_error = Invalid_declaration | Duplicate | Missing_binding | Foreign_declaration | Limit

module Events = Map.Make(struct
  type t = string * int
  let compare (a,v) (b,w) =
    match String.compare a b with 0 -> Int.compare v w | order -> order
end)

type compiled = { declaration : declaration; handlers : binding list }
type registry = { entries : compiled Events.t; running : bool Atomic.t }
let name = D.name
let version = D.version
let codec = D.codec
let same_event = D.same_declaration
let subscriber listener = listener.spec
let decode event = D.Codec.decode (D.codec event)
let key event = D.name event, D.version event
let rec must_propagate = function
  | Eio.Cancel.Cancelled _ | Out_of_memory | Stack_overflow | Sys.Break -> true
  | Eio.Exn.Multiple causes -> List.exists (fun (cause, _) -> must_propagate cause) causes
  | _ -> false

let protect_callback ~failure f =
  match f () with
  | result -> result
  | exception exn ->
      let backtrace = Printexc.get_raw_backtrace () in
      if must_propagate exn then Printexc.raise_with_backtrace exn backtrace else failure

let encode event value =
  protect_callback ~failure:None (fun () -> D.Codec.encode (D.codec event) value)
let ( let* ) = Result.bind
let checked result = Result.map_error (fun D.Invalid_declaration -> Invalid_declaration) result

let enum ~name ~version values ~equal =
  let* codec = protect_callback ~failure:(Error Invalid_declaration)
    (fun () -> checked (D.Codec.enum values ~equal)) in
  checked (D.declare ~name ~version ~codec)

let listener event ~name ~version ~slot ~order =
  if slot < 0 || slot > 7 || order < 0 || order > 65535 then Error Invalid_declaration else
  let* witness = checked (D.declare ~name ~version ~codec:(D.codec event)) in
  Ok {event; spec={name; version; slot; order}; witness}

let bind listener f = Bind (listener, f)
let spec (Bind (listener, _)) = listener.spec

let registry declarations subscriptions bindings =
  let rec declare entries = function
    | [] -> Ok entries
    | (Event event as declaration) :: rest ->
        let k = key event in
        if Events.mem k entries then Error Duplicate else
          declare (Events.add k {declaration; handlers=[]} entries) rest in
  let rec subscribe entries remaining = function
    | [] -> if remaining = [] then Ok entries else Error Foreign_declaration
    | Listener listener :: rest ->
        let k = key listener.event in
        match Events.find_opt k entries with
        | None -> Error Foreign_declaration
        | Some {declaration=Event original; _} when not (D.same_declaration original listener.event) ->
            Error Foreign_declaration
        | Some entry ->
            let collides binding =
              let other = spec binding in
              other.name = listener.spec.name || other.slot = listener.spec.slot || other.order = listener.spec.order in
            if List.exists collides entry.handlers then Error Duplicate else
            let matches, remaining = List.partition
              (fun (Bind (candidate, _)) -> D.same_declaration candidate.witness listener.witness) remaining in
            match matches with
            | [] -> Error Missing_binding
            | [binding] ->
                let entry = {entry with handlers=binding :: entry.handlers} in
                subscribe (Events.add k entry entries) remaining rest
            | _ -> Error Duplicate in
  if List.compare_length_with declarations 64 > 0 || List.compare_length_with subscriptions 512 > 0 ||
     List.compare_length_with bindings 512 > 0 then Error Limit else
  let* entries = declare Events.empty declarations in
  let* entries = subscribe entries bindings subscriptions in
  if Events.exists (fun _ entry -> entry.handlers = []) entries then Error Missing_binding else
  let sort entry = {entry with handlers=List.sort
    (fun a b -> Int.compare (spec a).order (spec b).order) entry.handlers} in
  Ok {entries=Events.map sort entries; running=Atomic.make false}

let contains registry event = match Events.find_opt (key event) registry.entries with
  | Some {declaration=Event original; _} -> same_event original event
  | None -> false

let descriptions registry =
  List.map (fun (_, {declaration=Event event; handlers}) ->
    {name=D.name event; version=D.version event; codes=D.Codec.codes (D.codec event);
     max_bytes=D.Codec.max_bytes; subscribers=List.map spec handlers}) (Events.bindings registry.entries)

let invoke code (Bind (listener, handle)) =
  match D.Codec.decode (D.codec listener.event) code with
  | None -> Error Public.Invalid_payload
  | Some value ->
      let disposition = protect_callback ~failure:Public.Failed (fun () ->
        match handle value with Accept -> Public.Accepted | Refuse -> Public.Refused) in
      Ok {Public.listener=listener.spec.name; version=listener.spec.version; disposition}

let publisher registry event =
  match Events.find_opt (key event) registry.entries with
  | Some {declaration=Event original; handlers} when D.same_declaration original event ->
      let publish value =
        if not (Atomic.compare_and_set registry.running false true) then Error Public.Busy else
        Fun.protect ~finally:(fun () -> Atomic.set registry.running false) (fun () ->
          Framework_request_context.for_listener @@ fun () ->
          match encode event value with
          | None -> Error Public.Invalid_payload
          | Some code ->
              let rec run steps = function
                | [] -> Ok (List.rev steps)
                | handler :: rest ->
                    let* step = invoke code handler in
                    let steps = step :: steps in
                    match step.disposition with
                    | Public.Accepted -> run steps rest
                    | Refused | Failed -> Ok (List.rev steps) in
              run [] handlers) in
      Ok (Event_capability.issue publish)
  | _ -> Error Foreign_declaration
