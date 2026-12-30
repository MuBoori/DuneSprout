"""Compare logical PostgreSQL state across disposable migration targets."""
import re


def read_catalog(sql, database):
    # PostgreSQL object identifiers, physical storage and wall-clock ledger times
    # are allocated independently. Compare names and server-deparsed definitions.
    queries = {
        "relations": """SELECT c.relname,c.relkind,c.relpersistence,c.relrowsecurity,c.relforcerowsecurity,
                               pg_get_userbyid(c.relowner),coalesce(c.relacl::text,'')
                        FROM pg_class c WHERE c.relnamespace='public'::regnamespace ORDER BY 1""",
        "columns": """SELECT c.relname,a.attnum,a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,
                             a.attidentity,a.attgenerated,coalesce(coll.collname,''),
                             coalesce(pg_get_expr(d.adbin,d.adrelid),'')
                      FROM pg_class c JOIN pg_attribute a ON c.oid=a.attrelid
                      LEFT JOIN pg_attrdef d ON d.adrelid=c.oid AND d.adnum=a.attnum
                      LEFT JOIN pg_collation coll ON coll.oid=a.attcollation
                      WHERE c.relnamespace='public'::regnamespace AND a.attnum>0 AND NOT a.attisdropped
                      ORDER BY 1,2""",
        "constraints": """SELECT c.relname,k.conname,k.convalidated,pg_get_constraintdef(k.oid)
                          FROM pg_constraint k JOIN pg_class c ON c.oid=k.conrelid
                          WHERE c.relnamespace='public'::regnamespace ORDER BY 1,2""",
        "indexes": """SELECT tablename,indexname,indexdef FROM pg_indexes WHERE schemaname='public' ORDER BY 1,2""",
        "sequences": """SELECT sequencename,data_type,start_value,min_value,max_value,increment_by,cycle,cache_size,last_value
                        FROM pg_sequences WHERE schemaname='public' ORDER BY 1""",
        "policies": """SELECT tablename,policyname,permissive,roles,cmd,qual,with_check FROM pg_policies
                       WHERE schemaname='public' ORDER BY 1,2""",
        "ledger": """SELECT position,version,checksum,batch FROM framework_internal.framework_migrations ORDER BY position""",
    }
    output = {key: sql(database, q) for key, q in queries.items()}
    relations = sql(database, "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY 1").splitlines()
    for tab in relations:
        assert re.fullmatch(r"[a-z_][a-z0-9_]*", tab)
        output["data." + tab] = sql(database, f'SELECT to_jsonb(t)::text FROM public."{tab}" t ORDER BY 1')
    return output
