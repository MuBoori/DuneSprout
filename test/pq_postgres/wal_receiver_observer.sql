-- Reviewed provisioning on the designated primary in a dedicated database.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;

DO $check_observer$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_roles AS observer
        WHERE observer.rolname = 'fw_wal_observer' AND observer.rolcanlogin
          AND NOT (observer.rolsuper OR observer.rolcreatedb OR observer.rolcreaterole
                   OR observer.rolreplication OR observer.rolbypassrls)
          AND NOT EXISTS (
              SELECT 1 FROM pg_catalog.pg_auth_members WHERE member = observer.oid
          )
    ) THEN
        RAISE EXCEPTION 'standby observer requires a dedicated login without role memberships'
            USING ERRCODE = '42501';
    END IF;
END;
$check_observer$;

REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON pg_catalog.pg_stat_wal_receiver FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pg_catalog.pg_stat_get_wal_receiver() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pg_catalog.pg_control_system() FROM PUBLIC;


CREATE TABLE public.fw_wal_observer_scope (
    sole boolean PRIMARY KEY CHECK (sole),
    login name NOT NULL,
    login_oid oid NOT NULL CHECK (login_oid <> 0::oid),
    system_identifier text COLLATE "C" NOT NULL
        CHECK (system_identifier ~ '^[1-9][0-9]{0,19}$')
);
INSERT INTO public.fw_wal_observer_scope
-- The physical protocol prints an unsigned 64-bit identifier. The catalog
-- exposes the same bits as signed bigint.
SELECT true, observer.rolname, observer.oid,
       CASE WHEN control.system_identifier < 0
            THEN (18446744073709551616 + control.system_identifier)::text
            ELSE control.system_identifier::text END
FROM pg_catalog.pg_roles AS observer
CROSS JOIN pg_catalog.pg_control_system() AS control
WHERE observer.rolname = 'fw_wal_observer';

CREATE VIEW public.fw_wal_receiver_identity WITH (security_invoker=true, security_barrier=true) AS
SELECT observer.system_identifier, session_user::text AS login,
       receiver.pid::bigint AS pid
FROM public.fw_wal_observer_scope AS observer
CROSS JOIN pg_catalog.pg_stat_wal_receiver AS receiver
WHERE observer.login=session_user AND current_user=session_user
  AND observer.login_oid=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=session_user)
  AND pg_catalog.pg_is_in_recovery()
  AND pg_catalog.current_setting('transaction_read_only')='on'
  AND receiver.status IS NULL
  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members WHERE member = observer.login_oid);

REVOKE ALL ON public.fw_wal_observer_scope, public.fw_wal_receiver_identity FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO fw_wal_observer;
GRANT SELECT ON public.fw_wal_observer_scope, public.fw_wal_receiver_identity TO fw_wal_observer;
GRANT SELECT(pid,status) ON pg_catalog.pg_stat_wal_receiver TO fw_wal_observer;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_get_wal_receiver() TO fw_wal_observer;
COMMIT;
