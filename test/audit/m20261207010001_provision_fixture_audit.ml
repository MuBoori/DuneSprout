(* The fixture installation's own reviewed head provisioning. Irreversible
   history: the head is never reseeded. *)
let migration = Framework_migrate.Migration.create
  ~version:"20261207010001" ~name:"provision_fixture_audit"
  ~up:[Framework_audit_postgres.provision ~capacity:4096] ~down:None
