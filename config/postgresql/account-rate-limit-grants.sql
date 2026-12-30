-- Run as the owner after creating the dedicated framework_account_limiter login.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_account_limiter;
GRANT SELECT ON public.fw_account_limit_gate, public.fw_account_limit_policies TO framework_account_limiter;
GRANT UPDATE (floor_ms) ON public.fw_account_limit_gate TO framework_account_limiter;
GRANT SELECT, INSERT, DELETE ON public.fw_account_limit_buckets TO framework_account_limiter;
GRANT UPDATE (attempts, expires_ms) ON public.fw_account_limit_buckets TO framework_account_limiter;
COMMIT;
