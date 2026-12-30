open Framework_crypto

module Bootstrap = Framework_crypto_bootstrap
module Internal = Framework_crypto_internal
module Purpose = Purpose (struct let name = "benchmark" end) ()

external token_thread_stop_ns : Internal.Native.context -> int = "bench_crypto_token_thread_stop_ns"

let get = function Ok value -> value | Error error -> failwith (Error.code error)
let require condition = if not condition then failwith "benchmark round trip failed"

let summarize operation warmup samples durations =
  Array.sort Float.compare durations;
  let percentile p = durations.(int_of_float (ceil (p *. float samples)) - 1) in
  Printf.printf "%-25s warmup=%d n=%d min=%.3f p50=%.3f p95=%.3f max=%.3f us\n"
    operation warmup samples durations.(0) (percentile 0.50) (percentile 0.95)
    durations.(samples - 1)

let timed ~warmup ~samples operation call consume =
  for _ = 1 to warmup do consume (call ()) done;
  let durations = Array.init samples (fun _ ->
    let start = Mtime_clock.counter () in
    let result = call () in
    let elapsed = Mtime_clock.count start in
    consume result;
    Mtime.Span.to_float_ns elapsed /. 1_000.)
  in
  summarize operation warmup samples durations

let bytes label wire = Printf.printf "%s=%d bytes\n" label (String.length wire)

let kem rt id =
  let generate () = get (Kem.generate rt ~id) in
  let destroy (private_, public) =
    Kem.destroy_private_key private_;
    Kem.destroy_public_key public
  in
  let observe label call consume = timed ~warmup:10 ~samples:100 label call consume in
  observe "ML-KEM-768 generate" generate destroy;
  let private_, public = generate () in
  Fun.protect ~finally:(fun () -> destroy (private_, public)) @@ fun () ->
  let encapsulate () = get (Kem.encapsulate rt public) in
  observe "ML-KEM-768 encapsulate" encapsulate (fun (_, shared) -> Kem.destroy_shared_secret shared);
  let ciphertext, shared = encapsulate () in
  Fun.protect ~finally:(fun () -> Kem.destroy_shared_secret shared) @@ fun () ->
  let decapsulate () = get (Kem.decapsulate rt private_ ciphertext) in
  observe "ML-KEM-768 decapsulate" decapsulate Kem.destroy_shared_secret;
  let recovered = decapsulate () in
  Fun.protect ~finally:(fun () -> Kem.destroy_shared_secret recovered) @@ fun () ->
  require (get (Kem.equal_secret rt shared recovered));
  bytes "kem-public-key" (get (Kem.public_key_to_bytes rt public));
  bytes "kem-ciphertext" (Kem.ciphertext_to_bytes ciphertext)

let signing rt id message =
  let generate () = get (Signing.generate rt Purpose.value ~id) in
  let destroy (private_, public) =
    Signing.destroy_private_key private_;
    Signing.destroy_public_key public
  in
  let observe label call consume = timed ~warmup:10 ~samples:100 label call consume in
  observe "ML-DSA-65 generate" generate destroy;
  let private_, public = generate () in
  Fun.protect ~finally:(fun () -> destroy (private_, public)) @@ fun () ->
  let sign () = get (Signing.sign rt Purpose.value private_ message) in
  observe "ML-DSA-65 sign" sign ignore;
  let signature = sign () in
  observe "ML-DSA-65 verify"
    (fun () -> get (Signing.verify rt Purpose.value public ~message signature)) require;
  bytes "signing-public-key" (get (Signing.public_key_to_bytes rt public));
  bytes "signature" (Signing.signature_to_bytes signature)

let password rt password =
  let input = get (Password.input password) in
  let hash () = get (Password.hash rt input) in
  let observe label call consume = timed ~warmup:2 ~samples:10 label call consume in
  observe "Argon2id hash" hash ignore;
  let record = hash () in
  observe "Argon2id verify" (fun () -> get (Password.verify rt input record)) require;
  bytes "password-record" (Framework_crypto_persistence.Password.record_to_string record)

let envelope rt id ~context plaintext =
  let key = get (Encryption.generate_key rt Purpose.value ~id) in
  Fun.protect ~finally:(fun () -> Encryption.destroy_key key) @@ fun () ->
  let ring = get (Encryption.keyring ~current:key ~previous:[]) in
  let seal () = get (Encryption.seal rt ring ~context plaintext) in
  let observe label call consume = timed ~warmup:10 ~samples:100 label call consume in
  observe "Envelope seal" seal ignore;
  let sealed = seal () in
  observe "Envelope open"
    (fun () -> get (Encryption.open_ rt ring ~context sealed))
    (fun opened -> require (String.equal plaintext opened));
  let wire = Encryption.envelope_to_bytes sealed in
  bytes "envelope" wire;
  Printf.printf "envelope-overhead=%d bytes\n" (String.length wire - String.length plaintext)

let thread_stop rt =
  let context = Internal.Runtime.context rt in
  let worker = Internal.Runtime.worker rt in
  let sample () =
    let ns = get (Internal.Worker.run worker (fun () -> token_thread_stop_ns context) ~dispose:ignore) in
    require (ns >= 0);
    float ns /. 1_000.
  in
  let warmup = 10 and samples = 100 in
  for _ = 1 to warmup do ignore (sample ()) done;
  summarize "OPENSSL_thread_stop_ex" warmup samples (Array.init samples (fun _ -> sample ()))

let () =
  let message = String.make 4096 'm' and plaintext = String.make 4096 'p'
  and context = String.make 32 'c' and password_input = String.make 24 'w' in
  let id = get (Key_id.make "bench") in
  Printf.printf "workers=1 waiting=8 in-flight=1 message=%d plaintext=%d context=%d purpose=%d password=%d key-id=%d bytes\n"
    (String.length message) (String.length plaintext) (String.length context)
    (String.length "benchmark") (String.length password_input) (String.length (Key_id.to_string id));
  Eio_main.run (fun env ->
    get (Bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 ~max_waiting:8
      (fun rt ->
        kem rt id;
        signing rt id message;
        password rt password_input;
        envelope rt id ~context plaintext;
        let token = get (Token.create rt Purpose.value) in
        bytes "token-wire" (get (Bootstrap.Provisioning.token_to_wire rt token));
        thread_stop rt;
        Ok ())))
