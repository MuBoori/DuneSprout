-- Install as the account migration owner, after provisioning a distinct
-- private LOGIN named framework_account_rehash with database CONNECT.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
CREATE SCHEMA framework_account_rehash_private;
REVOKE ALL ON SCHEMA framework_account_rehash_private FROM PUBLIC;

CREATE VIEW public.fw_account_rehash_v2 AS
  SELECT id, email_key COLLATE pg_catalog."C" AS email_key,
         verifier COLLATE pg_catalog."C" AS verifier, active, generation,
         credential_revision, lock_slot, NULL::pg_catalog.text AS replacement
  FROM public.fw_accounts
  WHERE id > 0 AND active AND generation > 0 AND credential_revision > 0
    AND credential_revision < 9223372036854775807
    AND pg_catalog.octet_length(verifier) = 81
    AND verifier COLLATE pg_catalog."C" ~ '^fw-argon2id-v1[$][A-Za-z0-9_-]{21}[AQgw][$][A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$';
REVOKE ALL ON public.fw_account_rehash_v2 FROM PUBLIC;

CREATE FUNCTION framework_account_rehash_private.apply_replacement() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $transition$
DECLARE
  changed bigint;
  own_pid integer := pg_catalog.pg_backend_pid();
BEGIN
  IF session_user <> 'framework_account_rehash'
     OR TG_OP <> 'UPDATE' OR TG_TABLE_SCHEMA <> 'public' OR TG_TABLE_NAME <> 'fw_account_rehash_v2'
     OR ROW(NEW.id, NEW.email_key, NEW.verifier, NEW.active, NEW.generation, NEW.credential_revision, NEW.lock_slot)
        IS DISTINCT FROM ROW(OLD.id, OLD.email_key, OLD.verifier, OLD.active, OLD.generation, OLD.credential_revision, OLD.lock_slot)
     OR NEW.replacement IS NULL OR pg_catalog.octet_length(NEW.replacement) <> 81
     OR NEW.replacement COLLATE pg_catalog."C" !~ '^fw-argon2id-v2[$][A-Za-z0-9_-]{21}[AQgw][$][A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$'
  THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid credential transition';
  END IF;

  -- At most one transition per outer transaction. PID-scoped transaction
  -- locks have no inter-listener contention and revert with a savepoint.
  IF EXISTS (SELECT FROM pg_catalog.pg_locks
              WHERE locktype = 'advisory' AND pid = own_pid AND granted
                AND classid = 69377101 AND objid = own_pid::pg_catalog.oid AND objsubid = 2)
  THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid credential transition';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(69377101, own_pid);

  UPDATE public.fw_accounts AS account
     SET verifier = NEW.replacement, credential_revision = OLD.credential_revision + 1
   WHERE account.id = OLD.id AND account.active AND OLD.active
     AND account.email_key COLLATE pg_catalog."C" = OLD.email_key COLLATE pg_catalog."C"
     AND account.verifier COLLATE pg_catalog."C" = OLD.verifier COLLATE pg_catalog."C"
     AND account.generation = OLD.generation AND account.credential_revision = OLD.credential_revision
     AND account.lock_slot = OLD.lock_slot
   RETURNING account.id INTO changed;
  IF changed IS NULL THEN RETURN NULL; END IF;
  RETURN NEW;
END
$transition$;
REVOKE ALL ON FUNCTION framework_account_rehash_private.apply_replacement() FROM PUBLIC;
CREATE TRIGGER fw_account_rehash_v2_transition INSTEAD OF UPDATE ON public.fw_account_rehash_v2
FOR EACH ROW EXECUTE FUNCTION framework_account_rehash_private.apply_replacement();

GRANT USAGE ON SCHEMA public TO framework_account_rehash;
GRANT SELECT, UPDATE (lock_slot) ON public.fw_accounts TO framework_account_rehash;
GRANT SELECT (id, email_key, verifier, active, generation, credential_revision, lock_slot),
      UPDATE (replacement) ON public.fw_account_rehash_v2 TO framework_account_rehash;
GRANT SELECT, INSERT, DELETE, UPDATE (observed_ms,idle_end_ms,revision)
  ON public.fw_sessions TO framework_account_rehash;
GRANT SELECT, UPDATE (physical,floor_ms)
  ON public.fw_session_gate, public.fw_form_gate, public.fw_login_gate TO framework_account_rehash;
GRANT SELECT, INSERT, DELETE, UPDATE (attempts,expires)
  ON public.fw_form_buckets, public.fw_login_buckets TO framework_account_rehash;
GRANT USAGE ON SEQUENCE public.fw_sessions_id_seq TO framework_account_rehash;
COMMIT;
