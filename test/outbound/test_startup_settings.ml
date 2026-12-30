(* outbound-01 Task 6: lexical startup settings, fixed error codes and the
   material frame. *)
module S = Framework_outbound_startup
module Er = Framework_outbound_internal.Error
module M = Framework_outbound_internal.Material

let ok = function Ok _ -> true | Error S.Invalid_settings -> false

let settings () =
  let s ?(helper = "/opt/fw/helper") ?(work = "/var/fw/work") ?(trust = "/etc/fw/trust.txt") ?max_resolutions
      ?max_helpers () = ok (S.settings ~helper ~work_directory:work ~trust_manifest:trust ?max_resolutions
                              ?max_helpers ()) in
  Alcotest.(check bool) "canonical absolute paths" true (s ());
  List.iter (fun helper -> Alcotest.(check bool) helper false (s ~helper ()))
    [""; "helper"; "./helper"; "/opt//helper"; "/opt/./helper"; "/opt/../helper"; "/opt/fw/"; "/opt/f w";
     "/opt/fw\nx"; "/opt/fw\127"; "/" ^ String.make 1024 'a'];
  Alcotest.(check bool) "relative work directory" false (s ~work:"work" ());
  Alcotest.(check bool) "relative trust file" false (s ~trust:"trust.txt" ());
  List.iter (fun (r, h, expected) ->
    Alcotest.(check bool) (Printf.sprintf "caps %d %d" r h) expected (s ~max_resolutions:r ~max_helpers:h ()))
    [1, 1, true; 256, 256, true; 0, 64, false; 32, 0, false; 257, 64, false; 32, 257, false; -1, 64, false]

let environment () =
  let read table name = List.assoc_opt name table in
  let all = ["FRAMEWORK_OUTBOUND_HELPER", "/opt/fw/helper"; "FRAMEWORK_OUTBOUND_WORK_DIRECTORY", "/var/fw/work";
             "FRAMEWORK_OUTBOUND_TRUST_FILE", "/etc/fw/trust.txt"] in
  let kind table = match S.settings_of_environment ~read:(read table) with
    | Ok None -> "none" | Ok (Some _) -> "some" | Error S.Invalid_settings -> "invalid" in
  Alcotest.(check string) "none" "none" (kind []);
  Alcotest.(check string) "all three" "some" (kind all);
  List.iter (fun (name, _) ->
    Alcotest.(check string) ("without " ^ name) "invalid" (kind (List.remove_assoc name all));
    Alcotest.(check string) ("only " ^ name) "invalid" (kind [List.find (fun (n, _) -> n = name) all]))
    all;
  Alcotest.(check string) "relative value" "invalid"
    (kind (("FRAMEWORK_OUTBOUND_HELPER", "helper") :: List.remove_assoc "FRAMEWORK_OUTBOUND_HELPER" all))

let codes () =
  List.iter (fun (error, code) -> Alcotest.(check string) code code (Er.code error))
    [ Er.Endpoint_disabled Er.Root_validity, "endpoint_disabled:root_validity";
      Er.Endpoint_disabled Er.Not_configured, "endpoint_disabled:not_configured";
      Er.Endpoint_disabled Er.Helper_refused, "endpoint_disabled:helper_refused";
      Er.Endpoint_disabled Er.Profile_unavailable, "endpoint_disabled:profile_unavailable";
      Er.Tls_refused Framework_outbound_internal.Status_record.Wrong_name, "tls_refused:wrong_name";
      Er.Tls_refused Framework_outbound_internal.Status_record.Helper_failed, "tls_refused:helper_failed";
      Er.Connect_failed, "connect_failed"; Er.Helper_broken, "helper_broken"; Er.Cancelled, "cancelled";
      Er.Address_refused Framework_outbound_internal.Address.Metadata, "address_refused:metadata";
      Er.Retry_exhausted (Er.Timeout Er.Connect), "retry_exhausted:timeout:connect";
      Er.Redirect_refused Er.Hop_limit, "redirect_refused:hop_limit"; Er.Outcome_unknown, "outcome_unknown" ];
  let labels = List.map Er.disabled_label
      Er.[Not_configured; Trust_manifest_invalid; Root_unreadable; Root_algorithm; Root_invalid; Root_validity;
          Crl_unreadable; Crl_algorithm; Crl_signature; Crl_stale; Profile_unavailable; Helper_refused] in
  Alcotest.(check int) "distinct disabled labels" 12 (List.length (List.sort_uniq compare labels))

let frame () =
  let r = M.{ root = "abc"; root_sha256 = ""; crl = None; crl_sha256 = None } in
  Alcotest.(check string) "root only" "\000\000\000\003abc\000\000\000\000" (M.frame r);
  Alcotest.(check string) "root and crl" "\000\000\000\003abc\000\000\000\002de" (M.frame { r with crl = Some "de" })

let () =
  Alcotest.run "outbound startup settings"
    [ "startup", [ Alcotest.test_case "settings" `Quick settings; Alcotest.test_case "environment" `Quick environment;
                   Alcotest.test_case "error codes" `Quick codes; Alcotest.test_case "material frame" `Quick frame ] ]
