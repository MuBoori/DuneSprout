-- After installing Queue_worker.Budget.schema, apply as queue table owner in
-- the application database. Retire any alternative worker credentials first.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '15s';
LOCK TABLE public.fw_job_budget_v1 IN ACCESS EXCLUSIVE MODE;
LOCK TABLE public.fw_jobs IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
  IF EXISTS (
       SELECT FROM pg_catalog.pg_class
       WHERE oid IN ('public.fw_jobs'::regclass,'public.fw_job_budget_v1'::regclass)
         AND (relrowsecurity OR relforcerowsecurity)
     )
    OR (SELECT count(*) FROM pg_catalog.pg_roles
      WHERE rolname IN ('framework_worker','framework_budget_worker')
        AND rolcanlogin AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)) <> 2
    OR EXISTS (
      SELECT FROM pg_catalog.pg_auth_members m JOIN pg_catalog.pg_roles r
        ON r.oid = m.roleid OR r.oid = m.member
        WHERE r.rolname = 'framework_budget_worker'
    )
  THEN RAISE EXCEPTION 'queue_budget_role_boundary';
  END IF;
END $$;

REVOKE ALL PRIVILEGES ON TABLE public.fw_jobs, public.fw_job_budget_v1 FROM framework_worker;
REVOKE ALL PRIVILEGES (id,op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
  ON TABLE public.fw_jobs FROM framework_worker;
REVOKE ALL PRIVILEGES (slot,guard,pin_a,pin_b,pin_c,pin_d,pin_e)
  ON TABLE public.fw_job_budget_v1 FROM framework_worker;

DO $$
BEGIN
  IF pg_catalog.has_table_privilege('framework_worker','public.fw_jobs',
       'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
     OR pg_catalog.has_any_column_privilege('framework_worker','public.fw_jobs',
       'SELECT, INSERT, UPDATE, REFERENCES')
     OR pg_catalog.has_table_privilege('framework_worker','public.fw_job_budget_v1',
       'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
     OR pg_catalog.has_any_column_privilege('framework_worker','public.fw_job_budget_v1',
       'SELECT, INSERT, UPDATE, REFERENCES')
     OR EXISTS (
       SELECT FROM pg_catalog.pg_roles
       WHERE rolname <> 'framework_worker'
       AND pg_catalog.pg_has_role('framework_worker',oid,'MEMBER')
       AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls
         OR pg_catalog.has_table_privilege(oid,'public.fw_jobs',
              'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
         OR pg_catalog.has_any_column_privilege(oid,'public.fw_jobs',
              'SELECT, INSERT, UPDATE, REFERENCES')
         OR pg_catalog.has_table_privilege(oid,'public.fw_job_budget_v1',
              'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
         OR pg_catalog.has_any_column_privilege(oid,'public.fw_job_budget_v1',
              'SELECT, INSERT, UPDATE, REFERENCES'))
      )
     OR EXISTS (
       SELECT FROM pg_catalog.pg_roles login
       WHERE login.rolcanlogin AND NOT login.rolsuper
         AND login.rolname <> 'framework_budget_worker'
         AND login.oid <> (SELECT relowner FROM pg_catalog.pg_class WHERE oid='public.fw_jobs'::regclass)
         AND EXISTS (
           SELECT FROM pg_catalog.pg_roles member
           WHERE (member.oid = login.oid OR pg_catalog.pg_has_role(login.oid,member.oid,'MEMBER'))
             AND pg_catalog.has_column_privilege(member.oid,'public.fw_jobs','attempt','UPDATE')
         )
     )
  THEN RAISE EXCEPTION 'queue_budget_role_boundary';
  END IF;
END $$;

GRANT USAGE ON SCHEMA public TO framework_budget_worker;
GRANT SELECT, UPDATE (state,active,attempt,next_ms,floor_ms,payload,reason)
  ON TABLE public.fw_jobs TO framework_budget_worker;
GRANT SELECT, UPDATE (guard) ON TABLE public.fw_job_budget_v1 TO framework_budget_worker;

DO $$
DECLARE
  budget_table oid := 'public.fw_job_budget_v1'::regclass;
  jobs_table oid := 'public.fw_jobs'::regclass;
  dedicated oid := 'framework_budget_worker'::regrole;
  retired oid := 'framework_worker'::regrole;
  budget_owner oid := (SELECT relowner FROM pg_catalog.pg_class WHERE oid=budget_table);
BEGIN
  -- Check actual ACL entries, including inherited/default and PUBLIC grants.
  IF EXISTS (
    SELECT FROM pg_catalog.pg_class c
      CROSS JOIN LATERAL pg_catalog.aclexplode(coalesce(c.relacl,pg_catalog.acldefault('r',c.relowner))) acl
    WHERE c.oid=budget_table AND acl.grantee<>budget_owner
      AND NOT (acl.grantee=dedicated AND acl.privilege_type='SELECT' AND NOT acl.is_grantable)
  ) OR EXISTS (
    SELECT FROM pg_catalog.pg_attribute a CROSS JOIN LATERAL pg_catalog.aclexplode(a.attacl) acl
    WHERE a.attrelid=budget_table AND a.attnum>0 AND NOT a.attisdropped AND acl.grantee<>budget_owner
      AND NOT (acl.grantee=dedicated AND a.attname='guard' AND acl.privilege_type='UPDATE' AND NOT acl.is_grantable)
  ) OR EXISTS (
    -- Built-in writer roles can acquire effective access without an ACL entry.
    SELECT FROM pg_catalog.pg_roles login
    WHERE login.rolcanlogin AND NOT login.rolsuper AND login.oid<>budget_owner
      AND EXISTS (
        SELECT FROM pg_catalog.pg_roles member
        WHERE (login.oid=member.oid OR pg_catalog.pg_has_role(login.oid,member.oid,'MEMBER'))
          AND pg_catalog.has_table_privilege(member.oid,budget_table,
                'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,SELECT WITH GRANT OPTION')
      )
  ) OR EXISTS (
    SELECT FROM pg_catalog.pg_class c
      CROSS JOIN LATERAL pg_catalog.aclexplode(coalesce(c.relacl,pg_catalog.acldefault('r',c.relowner))) acl
    WHERE c.oid=jobs_table AND acl.grantee IN (0,dedicated)
      AND NOT (acl.privilege_type='SELECT' AND NOT acl.is_grantable)
  ) OR pg_catalog.has_table_privilege(dedicated,jobs_table,
        'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,SELECT WITH GRANT OPTION')
    OR EXISTS (
      SELECT FROM pg_catalog.pg_attribute a
      WHERE a.attrelid=jobs_table AND a.attnum>0 AND NOT a.attisdropped
      AND (pg_catalog.has_column_privilege(dedicated,jobs_table,a.attnum,
               'INSERT,REFERENCES,SELECT WITH GRANT OPTION,UPDATE WITH GRANT OPTION')
        OR (a.attname NOT IN ('state','active','attempt','next_ms','floor_ms','payload','reason')
            AND pg_catalog.has_column_privilege(dedicated,jobs_table,a.attnum,'UPDATE')))
    )
  THEN RAISE EXCEPTION 'queue_budget_role_boundary';
  END IF;

  -- PostgreSQL 17 introduced MAINTAIN and the implicit pg_maintain role.
  -- The version branch avoids evaluating that privilege name on older systems.
  IF pg_catalog.current_setting('server_version_num')::integer >= 170000 THEN
    IF EXISTS (
         SELECT FROM pg_catalog.pg_roles member
         WHERE (member.oid IN (dedicated,retired) OR pg_catalog.pg_has_role(retired,member.oid,'MEMBER'))
           AND (pg_catalog.has_table_privilege(member.oid,jobs_table,'MAINTAIN')
             OR pg_catalog.has_table_privilege(member.oid,budget_table,'MAINTAIN'))
       )
    THEN RAISE EXCEPTION 'queue_budget_role_boundary';
    END IF;
  END IF;
END $$;
COMMIT;
