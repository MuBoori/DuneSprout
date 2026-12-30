"""Check typed B-tree index ordering, physical namespace and transactional DDL."""
import json
import os
import re
from pathlib import Path
import subprocess
import sys

socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")
exe = str(Path(sys.argv[1]).resolve())
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
        "-h", str(socket), "-d", "framework_test", "-U", "framework_admin"]


def sql(query):
    return subprocess.check_output([*psql, "-c", query], text=True, timeout=8).strip()


def run(mode, *args):
    return subprocess.check_output([exe, mode, *args], text=True, timeout=15).strip()


def ledger():
    return sql("SELECT count(*) FROM framework_internal.framework_migrations")


def installed():
    return sql("SELECT count(*) FROM pg_index WHERE indrelid='public.entries'::regclass "
               "AND indexrelid IN (to_regclass('public.entries_order'),to_regclass('public.entries_identity'))")


run("init")
sql("CREATE SCHEMA other; CREATE TABLE other.entries (id bigint); "
    "CREATE INDEX entries_order ON other.entries (id); "
    "ALTER ROLE framework_migrator SET search_path=other,public; "
    "GRANT SELECT ON public.entries TO framework_app")
shadow_oid = sql("SELECT 'other.entries_order'::regclass::oid")
sql("INSERT INTO public.entries(group_id,rank,label) "
    "SELECT i%16, CASE WHEN i%5<>0 THEN i%23 END, 'row-'||i FROM generate_series(1,4096) i")
sql("INSERT INTO public.entries DEFAULT VALUES; INSERT INTO public.entries DEFAULT VALUES")
run("refuse")
assert ledger() == "1" and installed() == "0"
sql("DELETE FROM public.entries WHERE id=(SELECT max(id) FROM public.entries WHERE label='sample')")
run("apply")
assert ledger() == "2" and installed() == "2"
run("drift")
catalog = sql("""
  SELECT am.amname, i.indisunique, i.indisvalid, i.indisready, i.indnkeyatts,
         i.indoption::text, pg_get_userbyid(c.relowner), c.relnamespace::regnamespace
    FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid JOIN pg_am am ON am.oid=c.relam
   WHERE i.indrelid='public.entries'::regclass AND i.indexrelid='public.entries_order'::regclass
""")
assert catalog == "btree|f|t|t|3|0 3 0|framework_migrator|public", catalog
assert sql("SELECT string_agg(a.attname,',' ORDER BY k.n) FROM pg_index i "
           "CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum,n) "
           "JOIN pg_attribute a ON a.attrelid=i.indrelid AND a.attnum=k.attnum "
           "WHERE i.indexrelid='public.entries_order'::regclass") == "group_id,rank,id"
assert sql("SELECT indisunique,indoption::text FROM pg_index "
           "WHERE indexrelid='public.entries_identity'::regclass") == "t|3 0"
sql("ANALYZE public.entries")
rows = json.loads(sql("SELECT json_agg(json_build_array(id,group_id,rank)) FROM public.entries"))
# PostgreSQL ASC defaults to NULLS LAST and DESC defaults to NULLS FIRST.
ordered = sorted(rows, key=lambda r: (r[1], r[2] is not None, -(r[2] or 0), r[0]))
for mode, expected in [("forward", ordered), ("backward", ordered[::-1])]:
    assert list(map(int, run(mode).splitlines())) == [r[0] for r in expected[:11]]
    plan = json.loads(sql("EXPLAIN (FORMAT JSON) " + run(mode + "-sql")))[0]["Plan"]
    assert plan["Node Type"] == "Limit" and len(plan["Plans"]) == 1, plan
    scan = plan["Plans"][0]
    assert scan["Node Type"] in ("Index Scan", "Index Only Scan"), scan
    assert scan["Index Name"] == "entries_order" and scan["Scan Direction"].lower() == mode, scan

sql("CREATE TABLE public.bookmarks (group_id bigint, label text, "
    "CONSTRAINT bookmark_fk FOREIGN KEY(group_id,label) REFERENCES public.entries(group_id,label))")
def identity(name):
    return sql(f"SELECT c.oid,c.relfilenode,i.indrelid,i.indkey,i.indoption FROM pg_class c "
               f"JOIN pg_index i ON i.indexrelid=c.oid WHERE c.oid=to_regclass('public.{name}')")


def foreign_dependency():
    return sql("SELECT oid,conindid,convalidated FROM pg_constraint WHERE conname='bookmark_fk'")


before = [identity("entries_order"), identity("entries_identity"), foreign_dependency()]
assert all(before)
sql("CREATE TABLE public.other_index_owner(id bigint); "
    "ALTER TABLE public.other_index_owner OWNER TO framework_migrator; "
    "CREATE INDEX wrong_owner_only ON public.other_index_owner(id); "
    "CREATE TABLE public.external_index_owner(id bigint); "
    "CREATE INDEX admin_owned_sort ON public.external_index_owner(id); "
    "CREATE INDEX wrong_shape_only ON public.entries(id DESC); "
    "CREATE INDEX wrong_partial_only ON public.entries(id) WHERE id>0; "
    "ALTER TABLE public.other_index_owner ADD CONSTRAINT mirrored_unique UNIQUE(id); "
    "ALTER TABLE public.other_index_owner ADD CONSTRAINT mirrored_exclusion EXCLUDE USING btree (id WITH =)")
for owner, kind, name in [("entries", "ordinary", "wrong_owner_only"),
                          ("entries", "ordinary", "wrong_shape_only"),
                          ("entries", "ordinary", "wrong_partial_only"),
                          ("entries", "unique", "entries_pkey"),
                          ("other_index_owner", "unique", "mirrored_unique"),
                          ("other_index_owner", "ordinary", "mirrored_exclusion"),
                          ("entries", "ordinary", "other_index_owner"),
                          ("external_index_owner", "ordinary", "admin_owned_sort")]:
    original = sql(f"SELECT 'public.{name}'::regclass::oid")
    run("rename-guard", owner, kind, name)
    assert sql(f"SELECT 'public.{name}'::regclass::oid") == original and ledger() == "2"
    assert sql("SELECT to_regclass('public.unexpected_rename') IS NULL") == "t"
assert sql("SELECT count(*) FROM pg_constraint WHERE conname IN "
           "('entries_pkey','mirrored_unique','mirrored_exclusion')") == "3"
# A relation occupies the second destination. The first rename must roll back.
sql("CREATE TABLE public.entries_by_label(id bigint)")
run("rename-collision")
assert ledger() == "2" and [identity("entries_order"), identity("entries_identity"), foreign_dependency()] == before
assert identity("entries_by_rank") == ""
sql("DROP TABLE public.entries_by_label")
run("rename")
assert ledger() == "3" and installed() == "0"
assert [identity("entries_by_rank"), identity("entries_by_label"), foreign_dependency()] == before
assert sql("SELECT 'other.entries_order'::regclass::oid") == shadow_oid
assert list(map(int, run("forward").splitlines())) == [r[0] for r in ordered[:11]]
renamed_plan = json.loads(sql("EXPLAIN (FORMAT JSON) " + run("forward-sql")))[0]["Plan"]
assert renamed_plan["Plans"][0]["Index Name"] == "entries_by_rank", renamed_plan
sql("INSERT INTO public.bookmarks SELECT group_id,label FROM public.entries ORDER BY id LIMIT 1")
orphan = subprocess.run([*psql, "-v", "VERBOSITY=verbose", "-c",
                         "INSERT INTO public.bookmarks VALUES(-1,'missing')"], text=True, capture_output=True, timeout=8)
assert orphan.returncode != 0 and re.search(r"^ERROR:\s+23503:", orphan.stderr, re.MULTILINE), orphan.stderr
assert re.search(r"^CONSTRAINT NAME:\s+bookmark_fk$", orphan.stderr, re.MULTILINE), orphan.stderr
run("undo-rename")
assert ledger() == "2" and installed() == "2"
assert [identity("entries_order"), identity("entries_identity"), foreign_dependency()] == before
assert identity("entries_by_rank") == "" and identity("entries_by_label") == ""
run("blocked-rollback")
assert installed() == "2" and ledger() == "2"
sql("DROP TABLE public.bookmarks")
sql("ALTER INDEX public.entries_order RENAME TO entries_order_declared")
for candidate in (
    "ON public.other_index_owner(id)",
    "ON public.entries(group_id,rank,id)",
    "ON public.entries(group_id,rank DESC,id) WHERE id > 0",
    "ON public.entries(group_id,rank DESC,id) INCLUDE(label)",
):
    sql("CREATE INDEX entries_order " + candidate)
    replacement = identity("entries_order")
    run("blocked-rollback")
    assert ledger() == "2" and identity("entries_order") == replacement
    assert identity("entries_order_declared") == before[0] and identity("entries_identity") == before[1]
    sql("DROP INDEX public.entries_order")
sql("ALTER INDEX public.entries_order_declared RENAME TO entries_order")
run("rollback")
assert installed() == "0" and ledger() == "1"
assert sql("SELECT 'other.entries_order'::regclass::oid") == shadow_oid
assert sql("SELECT count(*) FROM public.entries") == str(len(rows))
sql("INSERT INTO public.entries DEFAULT VALUES")
run("refuse")
assert ledger() == "1" and installed() == "0"
print("Verified mixed-direction typed B-trees, forward/backward plans and rows, namespace isolation, unique-build atomicity, OID-preserving guarded renames with live FK dependencies, and identity-checked restrictive rollback.")
