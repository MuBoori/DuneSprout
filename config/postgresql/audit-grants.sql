-- The reviewed audit grants. audit:install applies exactly these statements
-- (Postgres.Audit_adapter.grant_store) on its installing transaction, after the
-- audit-store migrations, for two dedicated private-socket logins that already
-- exist and are members of no role. The writer appends: it inserts entries
-- and advances the single head row by compare-and-set. Positions are explicit,
-- so no sequence is granted. It cannot change or remove entries, change
-- the capacity, the pins or the installation identity, or touch any other
-- table. Audit store v2 (add_operator_grants) adds the operator grant use
-- table: the writer inserts one row per consumed use in the same transaction
-- as its entry and reads only the grant and position columns, to count a
-- grant's uses and to find the intent a carried grant's outcome follows; it
-- cannot change or remove a use. For the same check and for the upgrade
-- gate it reads only the position, phase, trace, message version and grant
-- of entries, never their other fields or signatures: a carried grant must
-- be the grant its intent recorded in its own signed entry, not only in a
-- use row. The reader verifies with SELECT only.
-- The store refuses either login at checkout if it holds anything more: a
-- privilege on any other relation in a non-system schema, any role membership
-- (even NOINHERIT or INHERIT FALSE, which SET ROLE can still use, and
-- predefined roles), EXECUTE on a SECURITY DEFINER function outside
-- pg_catalog and information_schema, or CREATE on or ownership of any schema
-- outside pg_catalog, information_schema and pg_toast/pg_temp. Do not make
-- either login the owner of a schema. An extension that grants SELECT to
-- PUBLIC in a non-system schema (pg_stat_statements, PostGIS spatial_ref_sys)
-- makes both logins refused: install it in another database or revoke that
-- PUBLIC grant. Outside relations, either login is also refused if it owns a
-- large object, a large object grants it or PUBLIC any privilege,
-- lo_compat_privileges is on, or it holds USAGE on a foreign-data wrapper or
-- foreign server. Privileges in other databases are not checked.
GRANT USAGE ON SCHEMA public TO framework_audit_writer, framework_audit_reader;
GRANT INSERT, SELECT (position, phase, trace, message_version, "grant") ON public.fw_audit_entry
  TO framework_audit_writer;
GRANT SELECT, UPDATE (position, last_signature, last_time_ms) ON public.fw_audit_head
  TO framework_audit_writer;
GRANT SELECT ON public.fw_audit_entry, public.fw_audit_head TO framework_audit_reader;
GRANT INSERT, SELECT ("grant", position) ON public.fw_operator_grant_use TO framework_audit_writer;
GRANT SELECT ON public.fw_operator_grant_use TO framework_audit_reader;
