(* The demo installation's reviewed audit head provisioning, after the
   framework create_operator_audit migration. Irreversible history: the head
   is never reseeded and its capacity is fixed. *)
let migration = Framework_migrate.Migration.create ~version:"20261207020000" ~name:"provision_demo_audit"
  ~up:[Framework_audit_postgres.provision ~capacity:4096] ~down:None
