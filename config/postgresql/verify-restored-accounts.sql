-- Run after loading a separately authenticated checkpoint in the transaction
-- that restores runtime CONNECT. The caller must stop on any SQL error.
-- This check cannot grant access or change credentials.
DO $verify$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_temp.retained_accounts)
     OR EXISTS (
       SELECT FROM pg_temp.account_checkpoint AS restored
       FULL JOIN pg_temp.retained_accounts AS retained USING (id)
       WHERE restored.id IS NULL OR retained.id IS NULL
          OR restored.fingerprint COLLATE "C" IS DISTINCT FROM retained.fingerprint
     ) THEN
    RAISE EXCEPTION 'Account state does not match retained checkpoint' USING ERRCODE = 'P5103';
  END IF;
END
$verify$;
