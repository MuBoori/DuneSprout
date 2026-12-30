open Queue_declaration

let valid = function Ok value -> value | Error Invalid_declaration -> Alcotest.fail "expected valid declaration"
let rejects result = Alcotest.(check bool) "invalid declaration" true (Result.is_error result)
let enum entries = Codec.enum entries ~equal:Int.equal

let codecs () =
  let codec = valid (enum [1, "small"; 2, "LARGE"]) in
  Alcotest.(check (option string)) "encode" (Some "LARGE") (Codec.encode codec 2);
  Alcotest.(check (option int)) "decode exact" (Some 1) (Codec.decode codec "small");
  Alcotest.(check (option int)) "case sensitive" None (Codec.decode codec "large");
  Alcotest.(check (option string)) "unregistered value" None (Codec.encode codec 3);
  List.iter (fun entries -> rejects (enum entries))
    [[]; [1,"x"; 1,"y"]; [1,"x"; 2,"x"]; [1,""]; [1,"é"]; [1,"\x00"]; [1,"\n"]; [1,String.make 33 'x']];
  let rec cyclic = (1,"x") :: cyclic in
  rejects (enum cyclic);
  ignore (valid (enum (List.init 32 (fun i -> i, string_of_int i))));
  rejects (enum (List.init 33 (fun i -> i, string_of_int i)))

let jobs () =
  let codec = valid (enum [1,"process"]) in
  let job = valid (declare ~name:"report.generate_v2" ~version:65535 ~codec) in
  Alcotest.(check string) "stable name" "report.generate_v2" (name job);
  Alcotest.(check int) "version" 65535 (version job);
  List.iter (fun name -> rejects (declare ~name ~version:1 ~codec))
    [""; "2work"; "A"; "a/b"; "a b"; String.make 65 'a'];
  ignore (valid (declare ~name:(String.make 64 'a') ~version:1 ~codec));
  List.iter (fun version -> rejects (declare ~name:"work" ~version ~codec)) [0; -1; 65536]

let key_families () =
  let id = String.make 24 'a' in
  let occurrence = valid (occurrence_id id) in
  let codec = valid (enum [1,"run"]) in
  let ordinary = valid (declare ~name:"demo.run" ~version:1 ~codec) in
  let job slot = valid (declare_event_job ~slot ~name:"demo.run" ~version:1 ~codec) in
  for slot = 0 to 7 do
    let text = Printf.sprintf "event:%s%02x" id slot in
    let typed = Option.get (make_delivery_key occurrence ~slot) in
    Alcotest.(check string) "render" text (delivery_key_text typed);
    let parsed, parsed_slot = delivery_identity (Option.get (delivery_key_of_string text)) in
    Alcotest.(check (pair string int)) "restore" (id,slot) (occurrence_text parsed, parsed_slot);
    Alcotest.(check bool) "expected class" true (accepts_key (job slot) text);
    List.iter (fun mismatch -> Alcotest.(check bool) "wrong family" false mismatch)
      [accepts_key ordinary text; accepts_key (job ((slot + 1) mod 8)) text;
       accepts_key (job slot) (String.make 32 'a')]
  done;
  List.iter (fun bad -> Alcotest.(check bool) "invalid key" true (delivery_key_of_string bad = None))
    ["event:" ^ id ^ "08"; "event:" ^ id ^ "0F"; "event:" ^ String.uppercase_ascii id ^ "00";
     String.make 32 'a'; "event:" ^ id ^ "0"; "event:" ^ id ^ "000"];
  List.iter (fun slot -> rejects (declare_event_job ~slot ~name:"demo.run" ~version:1 ~codec)) [-1;8];
  rejects (occurrence_id (String.make 25 'a'))

let unique_jobs () =
  let codec = valid (enum [1,"summary"; 2,"count"; 3,"other"]) in
  let scope value = valid (Uniqueness_scope.make value) in
  let mapping = function 1 | 2 -> scope "owner-a" | _ -> scope "owner-b" in
  let job = valid (declare_unique_job ~scope:mapping ~name:"demo.unique" ~version:1 ~codec) in
  let ordinary = valid (declare ~name:"demo.normal" ~version:1 ~codec) in
  let text job payload = Option.map Uniqueness_scope.to_string (uniqueness_scope job ~payload) in
  Alcotest.(check (option string)) "shared scope" (Some "owner-a") (text job "count");
  Alcotest.(check (option string)) "different scope" (Some "owner-b") (text job "other");
  Alcotest.(check (option string)) "unknown payload" None (text job "wrong");
  Alcotest.(check bool) "explicit declaration" true (unique job && not (unique ordinary));
  List.iter (fun label -> rejects (Uniqueness_scope.make label))
    ["";"a/b";"hello world";"UPPER";String.make 65 'a']

let batch_jobs () =
  let id = valid (Batch_key.id (String.make 24 'a')) in
  let codec = valid (enum [1,"run"]) in
  let member = valid (declare_batch_job ~name:"demo.member" ~version:1 ~codec) in
  let ordinary = valid (declare ~name:"demo.ordinary" ~version:1 ~codec) in
  let chain = valid (declare_chain_job ~name:"demo.chain" ~version:1 ~codec) in
  for position = 0 to 9 do
    let key = Option.get (Batch_key.step id position) in
    Alcotest.(check bool) "same batch position" true (Batch_key.read key = Some (id,position));
    Alcotest.(check bool) "explicit batch family" true
      (batch_job member && accepts_key member key && not (accepts_key ordinary key) && not (accepts_key chain key))
  done;
  Alcotest.(check bool) "position overflow" true (Batch_key.step id 10 = None);
  Alcotest.(check bool) "malformed key" true (Batch_key.read ("batch:" ^ String.make 24 'A' ^ "00") = None)

let chain_callback_keys () =
  let id = valid (Chain_key.id (String.make 24 'b')) in
  let codec = valid (enum [1,"run"]) in
  let chain = valid (declare_chain_job ~name:"demo.chain" ~version:1 ~codec) in
  let batch = valid (declare_batch_job ~name:"demo.batch" ~version:1 ~codec) in
  List.iter (fun position ->
    let key = Option.get (Chain_key.step id position) in
    Alcotest.(check bool) "typed chain callback position" true
      (Chain_key.read key = Some (id,position) && accepts_key chain key && not (accepts_key batch key)))
    [Chain_key.success;Chain_key.failure];
  Alcotest.(check bool) "only two additional slots" true (Chain_key.step id 10 = None)

let () = Alcotest.run "queue declarations" ["contracts", [
  Alcotest.test_case "finite enum codec" `Quick codecs;
  Alcotest.test_case "versioned job identity" `Quick jobs;
  Alcotest.test_case "isolated key families" `Quick key_families;
  Alcotest.test_case "typed uniqueness scope" `Quick unique_jobs;
  Alcotest.test_case "separate batch and callback key family" `Quick batch_jobs;
  Alcotest.test_case "ordered chain callback key positions" `Quick chain_callback_keys
]]
