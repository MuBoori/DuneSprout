"""Check the compiled point lookups against the migrated tables at capacity."""
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
demo, lookup = map(lambda path: str(Path(path).resolve()), sys.argv[1:])
assert json.loads(subprocess.check_output([demo, "migrate", "--json"], timeout=15))["ok"]
jobs, deliveries = subprocess.check_output([lookup], text=True, timeout=5).splitlines()
psql("MIGRATION", """
    INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
    SELECT lpad(to_hex(i),24,'0'),'demo.report_requested',1,'summary',1,2 FROM generate_series(1,4096) AS i;
    INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
    SELECT 'event:'||event_key||'00','demo.index_report',1,'summary',true,0,0,0,0,0,0
    FROM fw_event_occurrences ORDER BY id;
    INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,listener_version,
          job_name,job_version,op_key,original_job_id,pruned_job_id)
    SELECT id,s,s,name,1,name,1,'event:'||event_key||'0'||s,id+4096*s,
           CASE WHEN s=1 THEN id+4096 END
    FROM fw_event_occurrences CROSS JOIN (VALUES (0,'demo.index_report'),(1,'demo.audit_report')) slots(s,name);
    ANALYZE fw_jobs;
    ANALYZE fw_event_deliveries;
""")
failures = []
for table, query in (("fw_jobs", jobs), ("fw_event_deliveries", deliveries)):
    for mode in ("force_generic_plan", "force_custom_plan"):
        for outcome, key, rows in (("miss", "event:"+"f"*24+"00", 0),
                                   ("hit", "event:"+"0"*23+"1"+"00", 1)):
            report = psql("MIGRATION", f"""
                SET plan_cache_mode = {mode};
                PREPARE lookup(text) AS {query};
                EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) EXECUTE lookup('{key}');
            """)
            plan = json.loads(report)[0]["Plan"]
            scan, = plan["Plans"]
            removed = scan.get("Rows Removed by Filter", 0)
            print(table, mode, outcome, scan["Node Type"], "filtered", removed,
                  "buffers hit", scan["Shared Hit Blocks"], flush=True)
            if (scan.get("Relation Name") != table or "op_key" not in scan.get("Index Cond", "")
                    or plan["Actual Rows"] != rows or removed != 0):
                failures.append((table, mode, outcome, scan))
assert not failures, failures
