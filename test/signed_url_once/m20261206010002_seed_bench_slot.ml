(* Benchmark-only application seed: one slot large enough for a ten-second run. *)
let migration = Framework_migrate.Migration.create
  ~version:"20261206010002" ~name:"seed_bench_signed_url_slot"
  ~up:[Framework_signed_url_once.Migration.seed_slot ~slot:4L ~capacity:65536]
  ~down:None
