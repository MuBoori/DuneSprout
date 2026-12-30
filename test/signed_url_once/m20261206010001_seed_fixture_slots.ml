(* Fixture-owned application seed: purposes and capacities are immutable history. *)
let migration = Framework_migrate.Migration.create
  ~version:"20261206010001" ~name:"seed_fixture_signed_url_slots"
  ~up:[Framework_signed_url_once.Migration.seed_slot ~slot:1L ~capacity:3;
       Framework_signed_url_once.Migration.seed_slot ~slot:2L ~capacity:3;
       Framework_signed_url_once.Migration.seed_slot ~slot:3L ~capacity:4096]
  ~down:None
