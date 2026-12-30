-- The reviewed monitor grants for ops:status. Apply as the migration owner
-- after the queue storage migration, for a dedicated private-socket login
-- framework_monitor that already exists, is a member of no role and has
-- CONNECT on the database. Apply this file again after audit:install: the
-- audit column grants are added only when the audit store exists.
--
-- Column grants only. The monitor reads the lifecycle phase and timestamp of
-- each job (no payload, operation key, name, attempt or trace column, and no
-- trace table) and, once the audit store exists, the head position and
-- capacity and the position, phase and trace of each audit entry (no
-- signature, login, operation, outcome, code or key column). ops:status
-- refuses the login at checkout if it holds anything more or less: any other
-- table, column or sequence privilege in a non-system schema, a grant
-- option, membership in any role (even NOINHERIT or INHERIT FALSE, and
-- predefined roles), EXECUTE on a SECURITY DEFINER function outside
-- pg_catalog and information_schema, or CREATE on or ownership of any schema
-- outside pg_catalog, information_schema and pg_toast/pg_temp. An extension
-- that grants SELECT to PUBLIC in a non-system schema makes the login
-- refused, as for the audit logins. Outside relations, it is also refused if
-- it owns a large object, a large object grants it or PUBLIC any privilege,
-- lo_compat_privileges is on, or it holds USAGE on a foreign-data wrapper or
-- foreign server. Privileges in other databases are not checked.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_monitor;
GRANT SELECT (state, next_ms) ON public.fw_jobs TO framework_monitor;
DO $$
BEGIN
  IF pg_catalog.to_regclass('public.fw_audit_head') IS NOT NULL THEN
    GRANT SELECT (position, capacity) ON public.fw_audit_head TO framework_monitor;
    GRANT SELECT (position, phase, trace) ON public.fw_audit_entry TO framework_monitor;
  END IF;
END
$$;
COMMIT;
