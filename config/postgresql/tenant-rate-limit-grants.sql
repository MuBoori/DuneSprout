-- Apply after provisioning the dedicated framework_tenant_limiter role.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_tenant_limiter;
GRANT SELECT ON public.fw_tenant_limit_gate, public.fw_tenant_limit_policies TO framework_tenant_limiter;
GRANT UPDATE (floor_ms) ON public.fw_tenant_limit_gate TO framework_tenant_limiter;
GRANT SELECT, INSERT, DELETE ON public.fw_tenant_limit_buckets TO framework_tenant_limiter;
GRANT UPDATE (attempts, expires_ms) ON public.fw_tenant_limit_buckets TO framework_tenant_limiter;
COMMIT;
