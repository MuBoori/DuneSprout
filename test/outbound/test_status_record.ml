(* The helper's fixed status record (outbound-01 Task 5). The literal lines
   below are the ones lib/outbound_pq/native/client.c writes. *)
module S = Framework_outbound_internal.Status_record

let reasons = S.[ Wrong_name, "wrong_name"; Untrusted_root, "untrusted_root"; Issuer_algorithm, "issuer_algorithm";
                  Rsa_or_classical, "rsa_or_classical"; Version, "version"; Group, "group"; Cipher, "cipher";
                  Resumption, "resumption"; Early_data, "early_data"; Helper_failed, "helper_failed";
                  Revoked, "revoked"; Alpn, "alpn"; Peer_aborted, "peer_aborted"; Root_validity, "root_validity";
                  Crl_stale, "crl_stale" ]

let prefix = "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65"

let accepted () =
  let check line expected = Alcotest.(check bool) line true (S.parse line = Some expected) in
  check (prefix ^ " 12 3456 78901") (S.Profile_ok { handshake_ms = 12; wire_out = 3456; wire_in = 78901 });
  check (prefix ^ " 0 0 0") (S.Profile_ok { handshake_ms = 0; wire_out = 0; wire_in = 0 });
  check "TIMEOUT connect" S.Connect_timeout;
  check "TIMEOUT handshake" S.Handshake_timeout;
  check "FAILED connect" S.Connect_failed;
  List.iter (fun (r, l) -> Alcotest.(check string) "label" l (S.reason_label r); check ("REFUSED " ^ l) (S.Refused r))
    reasons;
  let p = { S.handshake_ms = 7; wire_out = 8; wire_in = 9 } in
  Alcotest.(check string) "profile line" (prefix ^ " 7 8 9") (S.profile_line p);
  Alcotest.(check bool) "round trip" true (S.parse (S.profile_line p) = Some (S.Profile_ok p))

let refused () =
  List.iter (fun line -> Alcotest.(check bool) line true (S.parse line = None))
    [ ""; "REFUSED"; "REFUSED environment"; "REFUSED arguments"; "REFUSED Wrong_name"; "REFUSED wrong_name ";
      "REFUSED  wrong_name"; "REFUSED wrong_name x"; "TIMEOUT total"; "TIMEOUT"; "FAILED"; "FAILED resolve";
      "PROFILE_READY"; "MATERIAL_OK"; "PROFILE_UNAVAILABLE";
      prefix; prefix ^ " 1 2"; prefix ^ " 1 2 3 4"; prefix ^ " 1 2 -3"; prefix ^ " 1 2 +3"; prefix ^ " 1 2 0x3";
      prefix ^ " 1 2 3 "; prefix ^ "  1 2 3"; prefix ^ " 1 2 3\r"; prefix ^ " 1 2 1234567890123";
      "PROFILE_OK tls1.2 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 1 2 3";
      "PROFILE_OK tls1.3 TLS_AES_128_GCM_SHA256 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 1 2 3";
      "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 X25519MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 1 2 3";
      "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa44 fresh no-early-data chain-mldsa65 1 2 3";
      "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 resumed no-early-data chain-mldsa65 1 2 3";
      "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh early-data chain-mldsa65 1 2 3";
      "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-rsa 1 2 3";
      "profile_ok tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 1 2 3";
      (* E6: near misses of the root_validity reason. *)
      "REFUSED Root_validity"; "REFUSED root-validity"; "REFUSED root_validity "; "REFUSED  root_validity";
      "REFUSED root_validity\r"; "REFUSED root_valid"; "REFUSED root_validityx"; "MATERIAL_REFUSED root_validity";
      "REFUSED ROOT_VALIDITY";
      (* E8: near misses of the crl_stale reason. *)
      "REFUSED Crl_stale"; "REFUSED crl-stale"; "REFUSED crl_stale "; "REFUSED crl_stalex"; "REFUSED crl_stal";
      "MATERIAL_REFUSED crl_stale"; "REFUSED CRL_STALE"; "REFUSED crl_stale\r" ]

(* E6: the exit status after PROFILE_OK. Only 0 (clean close_notify after the
   whole request was sent) is a complete exchange. *)
let endings () =
  let check code expected = Alcotest.(check bool) (string_of_int code) true (S.ending code = expected) in
  check 0 (Some S.Complete);
  check 1 (Some S.Failed);
  check 2 (Some S.Unclean_end);
  check 3 (Some S.Deadline);
  List.iter (fun code -> check code None) [ -1; 4; 5; 127; 128; 137; 255; 256; min_int; max_int ]

let () = Alcotest.run "outbound-status-record"
  [ "status record", [ Alcotest.test_case "accepted" `Quick accepted; Alcotest.test_case "refused" `Quick refused;
                         Alcotest.test_case "endings" `Quick endings ] ]
