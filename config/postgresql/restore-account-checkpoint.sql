-- Preprovisioned starter only. Run inside a fresh migration-owner transaction
-- with writers stopped. The projection is private. Never include it in logs.
-- See docs/verification/restore-drill.md for custody and recovery requirements.
SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '10s';
SET LOCAL row_security = off;
LOCK TABLE public.fw_accounts IN SHARE MODE;
DO $checkpoint$
BEGIN
  IF current_user <> 'framework_migrator' OR current_user <> session_user
     OR EXISTS (SELECT FROM pg_roles WHERE rolname = current_user AND rolsuper)
     OR NOT EXISTS (SELECT FROM pg_class WHERE oid = 'public.fw_accounts'::regclass
                    AND relowner = current_user::regrole AND relkind = 'r') THEN
    RAISE EXCEPTION 'Expected the starter migration owner' USING ERRCODE = '42501';
  END IF;
END
$checkpoint$;

-- A view lets verification see an explicitly reviewed correction made
-- later in this transaction. No verifier or address leaves the database.
CREATE TEMP VIEW account_checkpoint AS
  SELECT id, encode(sha256(convert_to(json_build_array(
           'starter-account-v1', id, email_key, verifier, active, generation, credential_revision
         )::text, 'UTF8')), 'hex') AS fingerprint
  FROM public.fw_accounts;
CREATE TEMP TABLE retained_accounts (
  id bigint PRIMARY KEY CHECK (id > 0),
  fingerprint text NOT NULL CHECK (fingerprint COLLATE "C" ~ '^[0-9a-f]{64}$')
) ON COMMIT DROP;
