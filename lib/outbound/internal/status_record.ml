type profile = { handshake_ms : int; wire_out : int; wire_in : int }
type reason = Wrong_name | Untrusted_root | Issuer_algorithm | Rsa_or_classical | Version | Group | Cipher
  | Resumption | Early_data | Helper_failed | Revoked | Alpn | Peer_aborted | Root_validity | Crl_stale
type t = Profile_ok of profile | Refused of reason | Connect_timeout | Handshake_timeout | Connect_failed

let labels = [ Wrong_name, "wrong_name"; Untrusted_root, "untrusted_root"; Issuer_algorithm, "issuer_algorithm";
               Rsa_or_classical, "rsa_or_classical"; Version, "version"; Group, "group"; Cipher, "cipher";
               Resumption, "resumption"; Early_data, "early_data"; Helper_failed, "helper_failed";
               Revoked, "revoked"; Alpn, "alpn"; Peer_aborted, "peer_aborted";
               Root_validity, "root_validity"; Crl_stale, "crl_stale" ]
let reason_label r = List.assoc r labels
let prefix = ["PROFILE_OK"; "tls1.3"; "TLS_AES_256_GCM_SHA384"; "MLKEM768"; "mldsa65"; "fresh"; "no-early-data"; "chain-mldsa65"]
let nat s = if s <> "" && String.length s <= 12 && String.for_all (function '0' .. '9' -> true | _ -> false) s
  then int_of_string_opt s else None

let parse line =
  match String.split_on_char ' ' line with
  | ["REFUSED"; label] -> Option.map (fun r -> Refused r) (List.find_map (fun (r, l) -> if l = label then Some r else None) labels)
  | ["TIMEOUT"; "connect"] -> Some Connect_timeout
  | ["TIMEOUT"; "handshake"] -> Some Handshake_timeout
  | ["FAILED"; "connect"] -> Some Connect_failed
  | words when List.length words = 11 && List.filteri (fun i _ -> i < 8) words = prefix ->
      (match List.filteri (fun i _ -> i >= 8) words with
       | [a; b; c] -> (match nat a, nat b, nat c with
           | Some handshake_ms, Some wire_out, Some wire_in -> Some (Profile_ok { handshake_ms; wire_out; wire_in })
           | _ -> None)
       | _ -> None)
  | _ -> None

let profile_line p = String.concat " " prefix ^ Printf.sprintf " %d %d %d" p.handshake_ms p.wire_out p.wire_in

type ending = Complete | Failed | Unclean_end | Deadline

let ending = function 0 -> Some Complete | 1 -> Some Failed | 2 -> Some Unclean_end | 3 -> Some Deadline | _ -> None
