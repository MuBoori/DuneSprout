-- Run as the owner after creating the dedicated framework_public_limiter login.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_public_limiter;
GRANT SELECT ON public.fw_public_limit_gate, public.fw_public_limit_policies TO framework_public_limiter;
GRANT UPDATE (floor_ms) ON public.fw_public_limit_gate TO framework_public_limiter;
GRANT SELECT, INSERT, DELETE ON public.fw_public_limit_buckets TO framework_public_limiter;
GRANT UPDATE (attempts, expires_ms) ON public.fw_public_limit_buckets TO framework_public_limiter;
COMMIT;
