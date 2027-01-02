-- Exact policy for the four-migration starter and the synthetic effects table.
-- Run inside the transaction that grants CONNECT, before making grants visible.
SET LOCAL search_path = pg_catalog;
DO $review$
DECLARE
  owner_id oid := 'framework_migrator'::regrole;
  schemas oid[] := ARRAY['public'::regnamespace, 'framework_internal'::regnamespace];
  identities oid[] := ARRAY[owner_id, 'framework_account'::regrole,
    'framework_account_setup'::regrole, 'framework_owner_notes'::regrole,
    'framework_queue_worker'::regrole];
BEGIN
  IF current_user <> 'framework_migrator'
     OR EXISTS (SELECT FROM pg_roles WHERE oid = ANY(identities)
                AND (NOT rolcanlogin OR rolsuper OR rolcreatedb OR rolcreaterole
                     OR rolreplication OR rolbypassrls))
     OR EXISTS (SELECT FROM pg_auth_members
                WHERE member = ANY(identities) OR roleid = ANY(identities)) THEN
    RAISE EXCEPTION 'Unexpected starter role configuration' USING ERRCODE = 'P5101';
  END IF;

  -- An unchanged table ACL can expose new columns. Pin the data visible
  -- through each table and refuse unreviewed objects in the two schemas.
  IF EXISTS (
    WITH tables(obj, cols) AS (VALUES
      ('framework_internal.framework_migrations', 'position,version,checksum,batch,applied_at'),
      ('public.effects', 'id'),
      ('public.fw_accounts', 'id,email_key,verifier,active,generation,credential_revision,lock_slot'),
      ('public.fw_form_buckets', 'key,attempts,expires'),
      ('public.fw_form_gate', 'id,generation,physical,capacity,width_ms,global_limit,peer_limit,identifier_limit,floor_ms'),
      ('public.fw_job_gate', 'gate_key,physical,floor_ms'),
      ('public.fw_jobs', 'id,op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot'),
      ('public.fw_login_buckets', 'key,attempts,expires'),
      ('public.fw_login_gate', 'id,generation,physical,capacity,width_ms,global_limit,peer_limit,identifier_limit,floor_ms'),
      ('public.fw_native_items', 'id,op_key,original_job_id,mode,requested_delay_ms,pruned_job_id'),
      ('public.fw_native_receipts', 'id,work_item_id'),
      ('public.fw_owner_notes', 'id,owner_id,revision,body'),
      ('public.fw_session_gate', 'gate_key,version,capacity,physical,floor_ms'),
      ('public.fw_sessions',
       'id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,observed_ms,idle_end_ms,absolute_end_ms,recipient_lock')
    ), expected AS (
      SELECT obj, 'r' AS kind, string_to_array(cols, ',') AS columns FROM tables
      UNION ALL
      SELECT obj, 'S', NULL::text[] FROM unnest(ARRAY[
        'framework_internal.framework_migrations_position_seq', 'public.fw_accounts_id_seq',
        'public.fw_jobs_id_seq', 'public.fw_native_items_id_seq', 'public.fw_native_receipts_id_seq',
        'public.fw_owner_notes_id_seq', 'public.fw_sessions_id_seq']) obj
    ), actual AS (
      SELECT nspname || '.' || relname AS obj, relkind::text AS kind,
        CASE WHEN relkind = 'r' THEN ARRAY(
          SELECT attname::text FROM pg_attribute WHERE attrelid = c.oid
            AND attnum > 0 AND NOT attisdropped ORDER BY attnum) END AS columns
      FROM pg_class c JOIN pg_namespace n ON c.relnamespace = n.oid
      WHERE relnamespace = ANY(schemas) AND relkind IN ('r','p','v','m','S','f','c')
    )
    (TABLE actual EXCEPT ALL TABLE expected)
    UNION ALL (TABLE expected EXCEPT ALL TABLE actual)
  ) OR EXISTS (SELECT FROM pg_default_acl WHERE defaclnamespace = 0 OR defaclnamespace = ANY(schemas))
    OR EXISTS (SELECT FROM pg_proc WHERE pronamespace = ANY(schemas))
    OR EXISTS (SELECT FROM pg_class c WHERE relnamespace = ANY(schemas)
               AND (relrowsecurity OR relforcerowsecurity
                    OR EXISTS (SELECT FROM pg_policy WHERE polrelid = c.oid)
                    OR EXISTS (SELECT FROM pg_rewrite WHERE ev_class = c.oid)
                    OR EXISTS (SELECT FROM pg_trigger WHERE tgrelid = c.oid AND NOT tgisinternal))) THEN
    RAISE EXCEPTION 'Unexpected restored object or default privilege' USING ERRCODE = 'P5104';
  END IF;

  IF EXISTS (
    -- Each tuple expands to role, object, privilege and optional column.
    -- A whole-table privilege is intentionally distinct from a column grant.
    WITH policy(who, objects, rights, cols) AS (VALUES
      ('account,owner_notes,queue_worker', '@database', 'CONNECT', NULL),
      ('account,account_setup,owner_notes,queue_worker', '@public', 'USAGE', NULL),
      ('account', 'fw_accounts', 'SELECT', NULL),
      ('account,owner_notes', 'fw_accounts', 'UPDATE', 'lock_slot'),
      ('account', 'fw_sessions', 'SELECT,INSERT,DELETE', NULL),
      ('account', 'fw_sessions', 'UPDATE', 'observed_ms,idle_end_ms,revision'),
      ('account', 'fw_session_gate,fw_form_gate,fw_login_gate', 'SELECT', NULL),
      ('account', 'fw_session_gate,fw_form_gate,fw_login_gate', 'UPDATE', 'physical,floor_ms'),
      ('account', 'fw_form_buckets,fw_login_buckets', 'SELECT,INSERT,DELETE', NULL),
      ('account', 'fw_form_buckets,fw_login_buckets', 'UPDATE', 'attempts,expires'),
      ('account', 'fw_sessions_id_seq', 'USAGE', NULL),
      ('account_setup', 'fw_accounts', 'SELECT', 'id,email_key'),
      ('account_setup', 'fw_accounts', 'INSERT', 'email_key,verifier,active,generation,credential_revision,lock_slot'),
      ('account_setup', 'fw_accounts_id_seq', 'USAGE', NULL),
      ('owner_notes', 'fw_accounts', 'SELECT', 'id,active,generation,credential_revision'),
      ('owner_notes', 'fw_session_gate', 'SELECT', 'gate_key,version,capacity,physical,floor_ms'),
      ('owner_notes', 'fw_session_gate', 'UPDATE', 'floor_ms'),
      ('owner_notes', 'fw_sessions', 'SELECT',
        'id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,observed_ms,idle_end_ms,absolute_end_ms'),
      ('owner_notes', 'fw_sessions', 'UPDATE', 'recipient_lock'),
      ('owner_notes', 'fw_owner_notes', 'SELECT', 'id,owner_id,revision,body'),
      ('owner_notes', 'fw_owner_notes', 'INSERT', 'owner_id,revision,body'),
      ('owner_notes', 'fw_owner_notes', 'UPDATE', 'revision,body'),
      ('owner_notes', 'fw_owner_notes', 'DELETE', NULL),
      ('owner_notes', 'fw_owner_notes_id_seq,fw_jobs_id_seq,fw_native_items_id_seq', 'USAGE', NULL),
      ('owner_notes', 'fw_job_gate', 'SELECT', NULL),
      ('owner_notes', 'fw_job_gate', 'UPDATE', 'physical,floor_ms'),
      ('owner_notes,queue_worker', 'fw_jobs,fw_native_items', 'SELECT', NULL),
      ('owner_notes', 'fw_jobs', 'INSERT',
        'op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot'),
      ('owner_notes', 'fw_jobs', 'UPDATE', 'lock_slot'),
      ('owner_notes', 'fw_native_items', 'INSERT', 'op_key,original_job_id,mode,requested_delay_ms'),
      ('owner_notes', 'fw_native_receipts', 'SELECT', 'work_item_id'),
      ('queue_worker', 'fw_jobs', 'UPDATE', 'state,active,attempt,next_ms,floor_ms,payload,reason'),
      ('queue_worker', 'fw_native_receipts', 'SELECT', NULL),
      ('queue_worker', 'fw_native_receipts', 'INSERT', 'work_item_id'),
      ('queue_worker', 'fw_native_receipts_id_seq', 'USAGE', NULL),
      ('queue_worker', 'effects', 'INSERT,SELECT', NULL)
    ), expected AS (
      SELECT 'framework_' || r, obj, priv, col, false, owner_id
      FROM policy, unnest(string_to_array(who, ',')) r,
           unnest(string_to_array(objects, ',')) obj,
           unnest(string_to_array(rights, ',')) priv,
           unnest(coalesce(string_to_array(cols, ','), ARRAY[NULL::text])) col
    ), relations AS (
      SELECT oid, relname, relowner, relacl FROM pg_class
      WHERE relnamespace = ANY(schemas) AND relkind IN ('r','S')
    ), inventory(obj, col, owned_by, acl) AS (
      SELECT '@database', NULL::text, datdba, coalesce(datacl, acldefault('d', datdba))
        FROM pg_database WHERE datname = current_database()
      UNION ALL
      SELECT '@' || nspname, NULL, nspowner, nspacl FROM pg_namespace
        WHERE nspname IN ('public','framework_internal')
      UNION ALL
      SELECT relname::text, NULL, relowner, relacl FROM relations
      UNION ALL
      SELECT relname::text, attname::text, relowner, attacl FROM relations
        JOIN pg_attribute ON attrelid = oid WHERE attnum > 0 AND NOT attisdropped
    ), actual AS (
      SELECT pg_get_userbyid(grantee)::text, obj, privilege_type, col, is_grantable, grantor
        FROM inventory, aclexplode(acl)
        WHERE grantee <> owner_id
    )
    SELECT 1 FROM inventory WHERE owned_by <> owner_id
    UNION ALL SELECT 1 FROM (TABLE actual EXCEPT ALL TABLE expected) unexpected
    UNION ALL SELECT 1 FROM (TABLE expected EXCEPT ALL TABLE actual) missing
  ) THEN
    RAISE EXCEPTION 'Unexpected restored ownership or grants' USING ERRCODE = 'P5102';
  END IF;

  -- The session reset checked this earlier in a different transaction.
  -- Keep external connection admission closed throughout the restore.
  IF EXISTS (SELECT FROM pg_stat_activity WHERE datname = current_database()
             AND pid <> pg_backend_pid()) THEN
    RAISE EXCEPTION 'Restore target is no longer isolated' USING ERRCODE = '55006';
  END IF;
END
$review$;
