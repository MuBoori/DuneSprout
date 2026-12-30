open Cmdliner
open Cli_output
module Service = Demo_report_service
let ( let* ) = Result.bind

type operation = Publish | Status
let name = function Publish -> "event:publish" | Status -> "event:status"
let invalid () = fail 2 "invalid_input" "Invalid event request"
let local_refusal = "Event operations require development or test"

let delivery_entry (delivery : Service.delivery) =
  let phase = match delivery.state with
    | Live phase -> Queue_cli.phase_name phase
    | Pruned -> "pruned" in
  `Assoc ["slot", `Int delivery.slot; "order", `Int delivery.order; "listener", `String delivery.listener;
          "version", `Int delivery.version; "phase", `String phase; "receipt_present", `Bool delivery.receipt_present]

let result = function
  | Service.Committed deliveries ->
      Ok (`Assoc ["status", `String "committed"; "deliveries", `List (List.map delivery_entry deliveries)])
  | Not_observed -> Ok (`Assoc ["status", `String "not_observed"])
  | Invalid -> invalid ()
  | Conflict -> fail 4 "conflict" "Event identifier belongs to a different intent"
  | Full -> fail 4 "full" "Event or queue capacity reached"
  | Commit_unknown -> fail 4 "commit_unknown" "Commit outcome unknown. Inspect event status before further action."
  | Indeterminate -> fail 4 "indeterminate" "Event evidence is indeterminate"
  | Unavailable -> fail 4 "unavailable" "Event service unavailable"

let run operation jobs event_id mode json () =
  let execute () =
    let* () = Queue_cli.local_environment ~production_message:local_refusal () in
    let* mode = match Demo_report_plan.decode mode with
      | Some mode when Service.valid_event_id event_id -> Ok mode
      | _ -> invalid () in
    let* config = Queue_cli.local_config Queue_cli.producer in
    let unavailable = match operation with Publish -> Service.Unavailable | Status -> Service.Indeterminate in
    let call = match operation with Publish -> Service.publish | Status -> Service.status in
    Queue_cli.with_local_pool ~config ~on_error:(fun () -> result unavailable) (fun _env pool ->
      match Service.bind ~pool jobs with
      | Error _ -> fail 2 "invalid_event_registry" "Invalid event registry"
      | Ok service -> result (call service ~event_id mode)) in
  emit ~json (name operation) (execute ())

let commands jobs =
  let required name docv doc =
    Arg.(required & opt (some string) None & info [name] ~docv ~doc) in
  let id = required "event-id" "ID" "Stable 24-character lowercase hexadecimal occurrence identifier." in
  let mode = required "mode" "MODE" "Original report mode (summary or count)." in
  (* Only local database reads and writes are registered here. *)
  let command operation ~doc ~(effect_kind : [`Database_write | `Database_read]) ~locking =
    let term = Term.(const (run operation jobs) $ id $ mode $ Migration_cli.json) in
    match effect_kind with
    | `Database_write -> Queue_cli.local_write ~refusal:local_refusal ~name:(name operation) ~doc term
    | `Database_read -> Queue_cli.local_read ~refusal:local_refusal ~locking ~name:(name operation) ~doc term in
  [command Publish ~doc:"Publish a report request and enqueue its registered listeners atomically."
     ~effect_kind:`Database_write ~locking:Unspecified;
   command Status ~doc:"Inspect a report request and its ordered listener receipts under row locks."
     ~effect_kind:`Database_read ~locking:Event_observation]
