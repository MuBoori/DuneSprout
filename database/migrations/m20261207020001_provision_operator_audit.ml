(* Reviewed audit-head provisioning for generated applications and the
   scheduler example, after the framework create_operator_audit migration.
   A capacity of 65,536 entries holds about 32,000 audited invocations
   (intent plus outcome) in a few hundred MiB. Irreversible history: the head
   is never reseeded and its capacity is fixed. *)
let migration = Framework_migrate.Migration.create ~version:"20261207020001" ~name:"provision_operator_audit"
  ~up:[Framework_audit_postgres.provision ~capacity:65536] ~down:None
