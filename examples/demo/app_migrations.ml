let manifest = Framework_migrate.Migration.manifest [
  M20261203000001_create_notes.migration;
  M20261204010000_create_account_login.migration;
  M20261204020000_create_queue_storage.migration;
  M20261204020001_create_work_items.migration;
  M20261204030000_create_event_delivery.migration;
  M20261204035959_add_recipient_session_lock.migration;
  M20261204040000_create_notification_inbox.migration;
  M20261204050000_create_tenant_storage.migration;
  M20261204060000_create_work_retries.migration;
]

(* The operator audit store: its own manifest and ledger, installed once by
   audit:install before any audited migrate, independent of [manifest]. The
   pins are the reviewed versions and checksums; audit:install refuses a
   compiled manifest that differs. Keep these migrations immutable. *)
let operator_audit = Framework_migrate.Migration.manifest [
  M20261207010000_create_operator_audit.migration;
  M20261207020000_provision_demo_audit.migration;
  M20261207111020_add_audit_key_pin.migration;
  M20261208120000_add_operator_grants.migration;
]

let operator_audit_pins = [
  "20261207010000", "658b8bd65881a2066c634c074d1e318ec9a828f905a1f66a3bff51e0314dea87";
  "20261207020000", "40cf014bd1f041c7e27cd81d56694cb197801fcce613d3ed018d4b7cff523130";
  "20261207111020", "4a1445a1f4eafd3915463208092714556ff989e1c673848f4a6a829e3791e9de";
  "20261208120000", "f6013962627f8830093999f6ec7281aefbfdd18537444c6bc647c9b2d3c7a8a1";
]

(* A separately reviewed baseline through the recipient lock. The pins are
   constants from the released ledger. Keep the old migrations immutable. *)
let snapshot =
  let module M = Framework_migrate.Migration in
  let module A = M20261204010000_create_account_login in
  let open Framework_db in
  let open A in
  let sessions_at_cut = Schema.create_table sessions [
    Schema.key_column (Query.Key.identity (number_at sessions "id"));
    Schema.column ~unique:true "session_digest" (text 43);
    Schema.column "csrf_digest" (text 43);
    Schema.optional_reference (Query.column sessions "account_id" (Sql_type.option number)) ~parent:account_id;
    int_column "generation"; int_column "revision";
    Schema.time_column (time_at sessions "opened_ms"); Schema.time_column (time_at sessions "observed_ms");
    Schema.time_column (time_at sessions "idle_end_ms"); Schema.time_column (time_at sessions "absolute_end_ms");
    Schema.column "recipient_lock" (Sql_type.option number)] in
  let account_actions = [
    create_accounts; sessions_at_cut; create_session_gate; create_quota_gate form_gate; create_quota_gate login_gate;
    create_buckets form_buckets; create_buckets login_buckets;
    Schema.create_index ~name:"fw_sessions_idle_end_ms_id_idx" sessions ["idle_end_ms"; "id"];
    Schema.create_index ~name:"fw_form_buckets_expires_key_idx" form_buckets ["expires"; "key"];
    Schema.create_index ~name:"fw_login_buckets_expires_key_idx" login_buckets ["expires"; "key"];
    seed_session; seed_quota form_gate ~global:120L ~peer:20L ~identifier:1L;
    seed_quota login_gate ~global:60L ~peer:12L ~identifier:5L] in
  let prefix = [
    "20261203000001", "b4087817d0273c67fb92110a76970ddd13637623faee032fae724dfa2132bf52";
    "20261204010000", "4d18d3f8ab8d81bbbeff07c451194bed014d29623bdaca7e997733a17513acc5";
    "20261204020000", "613a66bd5b9d1a8f3bfd01e67b43abbd568768156ed2b62bc26ff6a76d37f5a9";
    "20261204020001", "d09b30daa23756826bcc63aa6ce86496ab789914260b821823ac4f84f8bcb349";
    "20261204030000", "04983f7ac060317ae6d83a2570b6eeccaa2e1092c7bc54ec48a211df84a2943a";
    "20261204035959", "37df49a1a013af418ef31091f18e011ce10237da356c1e0d4f408bd2b7cc8a6b";
  ] in
  Framework_migrate.Snapshot.create ~name:"demo_initial_six" ~prefix ~actions:(List.concat [
    M.up M20261203000001_create_notes.migration; account_actions;
    M.up M20261204020000_create_queue_storage.migration;
    M.up M20261204020001_create_work_items.migration;
    M.up M20261204030000_create_event_delivery.migration])

let snapshots = Framework_migrate.Snapshot.catalog [snapshot]
