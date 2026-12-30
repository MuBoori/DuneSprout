"""Cross-check local calendars against PostgreSQL and dispatch real schedule occurrences."""
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import json
import os
from pathlib import Path
import sys
import subprocess
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema
import test_account_catalog as catalog
catalog.require_owned_environment()
fixture, zones, demo, grants, schema, weekly_schema, monthly_schema = (Path(path).resolve() for path in sys.argv[1:])
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def check(args, env=None):
    process = subprocess.run(args,env=env,capture_output=True,text=True,timeout=20)
    assert process.returncode == 0 and not process.stderr, (args,process.stdout,process.stderr)
    return process.stdout.strip()


def sql(statement):
    return catalog.psql("MIGRATION",statement)


compiled = json.loads(check([zones,"catalog"]))
document = json.loads(schema.read_text())
contract = DiscoverySchema(document)
assert contract.accepts(compiled)
assert document["$defs"]["named-daily"]["properties"]["timezone"]["enum"] == json.loads(check([zones,"names"]))

daily_index = next(i for i,entry in enumerate(compiled) if entry["name"] == "daily")
assert compiled[daily_index]["timezone"] == "Australia/Lord_Howe"
for field,value in (("timezone","Unverified/Zone"),("fold","second"),("payload","hidden")):
    mutated = deepcopy(compiled)
    mutated[daily_index][field] = value
    assert not contract.accepts(mutated)

weekly = json.loads(check([zones,"weekly-catalog"]))
weekly_document = json.loads(weekly_schema.read_text())
weekly_contract = DiscoverySchema(weekly_document)
assert not contract.accepts(weekly)
assert weekly_contract.accepts(compiled + weekly)
assert weekly[0]["days"] == ["monday","tuesday","wednesday","thursday","friday"]
for malformed in ([], ["sunday","monday"], ["friday","friday"], ["funday"]):
    mutated = deepcopy(weekly)
    mutated[0]["days"] = malformed
    assert not weekly_contract.accepts(mutated)

# The oracle enumerates UTC instants and maps them to the wall time. It does
# not use PostgreSQL's local->UTC disambiguation policy for ambiguous folds.
for name, wall, utc_start, alternatives in (
    ("America/New_York","2025-03-09 02:30","2025-03-09 05:00",0),
    ("America/New_York","2025-11-02 01:30","2025-11-02 03:00",2),
    ("Europe/Dublin","2025-03-30 01:30","2025-03-30 00:00",0),
    ("Europe/Dublin","2025-10-26 01:30","2025-10-26 00:00",2),
    ("Australia/Lord_Howe","2025-10-05 02:15","2025-10-04 14:00",0),
    ("Australia/Lord_Howe","2025-04-06 01:45","2025-04-05 13:00",2),
    ("America/New_York","2025-03-10 02:30","2025-03-10 04:00",1),
    ("US/Eastern","2025-11-02 01:30","2025-11-02 03:00",2),
    ("Africa/Casablanca","2025-02-23 02:30","2025-02-23 00:00",2),
    ("Africa/Casablanca","2025-04-06 02:30","2025-04-06 00:00",0),
    ("Asia/Almaty","2024-02-29 23:30","2024-02-29 16:00",2),
    ("Pacific/Apia","2020-09-27 03:30","2020-09-26 12:00",0),
    ("Pacific/Apia","2022-09-25 03:30","2022-09-24 12:00",1),
    ("Pacific/Kiritimati","2025-02-03 00:15","2025-02-02 09:00",1),
    ("Etc/GMT+12","2025-02-03 23:30","2025-02-04 10:00",1),
    ("UTC","2025-02-03 00:15","2025-02-03 00:00",1),
    ("Asia/Katmandu","2025-02-03 00:05","2025-02-02 17:00",1),
):
    first = sql(f"SELECT floor(extract(epoch FROM timestamptz '{utc_start}+00')/60)::bigint")
    matches = sql(f"""
        SELECT (extract(epoch FROM tick)/60)::bigint
        FROM generate_series(timestamptz '{utc_start}+00',
            timestamptz '{utc_start}+00'+interval '239 minutes',interval '1 minute') tick
        WHERE tick AT TIME ZONE '{name}' = timestamp '{wall}' ORDER BY tick
    """).splitlines()
    assert len(matches) == alternatives, (name,wall,matches)
    if alternatives == 2:
        assert int(matches[1]) - int(matches[0]) == (30 if name == "Australia/Lord_Howe" else 60)
    hour,minute = wall.split()[1].split(":")
    actual = check([zones,"scan",name,hour,minute,first,"240"]).splitlines()
    assert actual == matches[:1], (name,wall,matches,actual)

# PostgreSQL derives ISODOW from the local civil date of every candidate.
# These pairs separate local weekday membership from the UTC weekday.
for name, wall, utc_start, days, count in (
    ("Pacific/Kiritimati","2025-02-03 00:15","2025-02-02 09:00","1",1),
    ("Pacific/Kiritimati","2025-02-03 00:15","2025-02-02 09:00","7",0),
    ("Etc/GMT+12","2025-02-02 23:30","2025-02-03 10:00","6,7",1),
    ("Etc/GMT+12","2025-02-02 23:30","2025-02-03 10:00","1,2,3,4,5",0),
    ("UTC","2025-02-03 00:00","2025-02-02 22:30","1",1),
    ("UTC","2025-02-02 23:59","2025-02-02 22:30","1",0),
    ("Asia/Katmandu","2025-02-03 00:05","2025-02-02 17:00","1,2,3,4,5",1),
    ("America/New_York","2025-03-09 02:30","2025-03-09 05:00","7",0),
    ("US/Eastern","2025-11-02 01:30","2025-11-02 03:00","7",2),
    ("Australia/Lord_Howe","2025-04-06 01:45","2025-04-05 13:00","7",2),
    ("Australia/Lord_Howe","2025-04-06 01:45","2025-04-05 13:00","6",0),
):
    first = sql(f"SELECT floor(extract(epoch FROM timestamptz '{utc_start}+00')/60)::bigint")
    matches = sql(f"""
        SELECT (extract(epoch FROM tick)/60)::bigint
        FROM generate_series(timestamptz '{utc_start}+00',
            timestamptz '{utc_start}+00'+interval '239 minutes',interval '1 minute') tick
        WHERE tick AT TIME ZONE '{name}' = timestamp '{wall}'
          AND extract(isodow FROM tick AT TIME ZONE '{name}') IN ({days})
        ORDER BY tick
    """).splitlines()
    assert len(matches) == count, (name,wall,days,matches)
    hour,minute = wall.split()[1].split(":")
    actual = check([zones,"scan-weekly",name,hour,minute,days,first,"240"]).splitlines()
    assert actual == matches[:1], (name,wall,days,matches,actual)


monthly = json.loads(check([zones,"monthly-catalog"]))
monthly_contract = DiscoverySchema(json.loads(monthly_schema.read_text()))
assert monthly and not weekly_contract.accepts(monthly)
assert monthly_contract.accepts(compiled + weekly + monthly)
assert all("payload" not in entry for entry in monthly)
[month_entry] = monthly
assert (month_entry["recurrence"], month_entry["day"]) == ("monthly_wall_clock", "last")
for bad_day in (0, 32, "31", "final"):
    malformed = deepcopy(monthly)
    malformed[0]["day"] = bad_day
    assert not monthly_contract.accepts(malformed)


# Match the calendar predicate after mapping every UTC candidate into the
# local date. The transitions are decided independently by PostgreSQL.
for name, wall, utc_start, day, count in (
    ("UTC","2024-02-29 12:15","2024-02-29 11:00","29",1),
    ("UTC","2024-02-29 12:15","2024-02-29 11:00","last",1),
    ("UTC","2025-02-28 12:15","2025-02-28 11:00","29",0),
    ("UTC","2025-02-28 12:15","2025-02-28 11:00","last",1),
    ("UTC","2025-04-30 12:15","2025-04-30 11:00","31",0),
    ("UTC","2025-04-30 12:15","2025-04-30 11:00","last",1),
    ("UTC","2025-04-29 12:15","2025-04-29 11:00","last",0),
    ("Pacific/Kiritimati","2025-01-01 00:15","2024-12-31 09:00","1",1),
    ("Pacific/Kiritimati","2025-01-01 00:15","2024-12-31 09:00","last",0),
    ("Etc/GMT+12","2024-12-31 23:30","2025-01-01 10:00","last",1),
    ("America/New_York","2025-03-09 02:30","2025-03-09 05:00","9",0),
    ("America/New_York","2025-11-02 01:30","2025-11-02 03:00","2",2),
    ("Australia/Lord_Howe","2025-10-05 02:15","2025-10-04 14:00","5",0),
    ("Australia/Lord_Howe","2025-04-06 01:45","2025-04-05 13:00","6",2),
    ("Asia/Almaty","2024-02-29 23:30","2024-02-29 16:00","last",2),
):
    first = sql(f"SELECT floor(extract(epoch FROM timestamptz '{utc_start}+00')/60)::bigint")
    if day == "last":
        calendar_filter = "extract(day FROM local_time + interval '1 day') = 1"
    else:
        calendar_filter = f"extract(day FROM local_time) = {int(day)}"
    matches = sql(f"""
        WITH candidates AS (
          SELECT tick, tick AT TIME ZONE '{name}' AS local_time
          FROM generate_series(timestamptz '{utc_start}+00',
              timestamptz '{utc_start}+00' + interval '239 minutes',interval '1 minute') tick)
        SELECT (extract(epoch FROM tick)/60)::bigint
        FROM candidates
        WHERE local_time = timestamp '{wall}' AND {calendar_filter}
        ORDER BY tick
    """).splitlines()
    assert len(matches) == count, (name,wall,day,matches)
    if count == 2:
        assert int(matches[1]) - int(matches[0]) == (30 if name == "Australia/Lord_Howe" else 60)
    hour,minute = wall.split()[1].split(":")
    actual = check([zones,"scan-monthly",name,hour,minute,day,first,"240"]).splitlines()
    assert actual == matches[:1], (name,wall,day,matches,actual)


def uri(role):
    return "postgresql:///?" + urlencode(dict(host=socket,dbname="framework_test",user=role))

remaining = int(sql("SELECT 60000-mod(floor(extract(epoch FROM clock_timestamp())*1000)::bigint,60000)"))
if remaining < 18_000:
    time.sleep(remaining / 1000 + .1)
# Prefer the fixed zone through its authoritative alias, so the real
# runner exercise also verifies canonicalization under independent processes.
clock = sql("""
  WITH sampled AS (SELECT date_trunc('minute',clock_timestamp()) AS utc)
  SELECT floor(extract(epoch FROM utc)/60)::bigint,
    extract(hour FROM utc AT TIME ZONE 'UTC')::int * 60 +
    extract(minute FROM utc AT TIME ZONE 'UTC')::int,
    extract(hour FROM utc AT TIME ZONE 'Pacific/Kiritimati')::int * 60 +
    extract(minute FROM utc AT TIME ZONE 'Pacific/Kiritimati')::int,
    extract(isodow FROM utc AT TIME ZONE 'Pacific/Kiritimati')::int,
    extract(day FROM utc AT TIME ZONE 'Pacific/Kiritimati')::int
  FROM sampled
""").split("|")
utc_minute,wall,weekly_wall,weekly_day,monthly_day = clock
env = dict(os.environ,FRAMEWORK_TEST_DAILY_WALL=wall,FRAMEWORK_TEST_DAILY_ZONE="UTC",
           FRAMEWORK_TEST_WEEKLY_WALL=weekly_wall,FRAMEWORK_TEST_WEEKLY_DAY=weekly_day,
           FRAMEWORK_TEST_MONTHLY_WALL=weekly_wall,FRAMEWORK_TEST_MONTHLY_DAY=monthly_day,
           FRAMEWORK_TEST_DAILY_URI=uri("framework_schedule_runner"),
           FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri("framework_worker"))
check([fixture,"migrate"],env)
for role in ("framework_producer","framework_worker","framework_maintenance","framework_schedule_runner"):
    catalog.psql("ADMIN",f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(grants.read_text())
catalog.psql("ADMIN","GRANT framework_producer TO framework_schedule_runner")
sql("""
GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,enabled,maintenance,last_minute,sequence),
  UPDATE (last_minute,sequence) ON fw_schedule_slots_v1 TO framework_schedule_runner;
GRANT SELECT (ring_slot,schedule_slot,minute,job_id), INSERT (ring_slot,schedule_slot,minute,job_id),
  UPDATE (minute,job_id) ON fw_schedule_receipts_v1 TO framework_schedule_runner;
""")
assert check([fixture,"run"],env) == "disabled"
for command in ("status", "identified-status"):
    assert check([fixture,command,"0"],env) == "invalid_database_value"
sql("UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=1")
with ThreadPoolExecutor(max_workers=2) as runners:
    outcomes = list(runners.map(lambda _: check([fixture,"run"],env).split(),range(2)))
assert sorted(row[0] for row in outcomes) == ["already_dispatched","dispatched"], outcomes
assert outcomes[0][1:] == outcomes[1][1:] and outcomes[0][1] == utc_minute, outcomes
for command in ("status", "identified-status"):
    assert check([fixture,command,utc_minute],env).split() == ["recorded",*outcomes[0][1:]]
assert sql("SELECT count(*) FROM fw_jobs") == "1"
worked = json.loads(check([demo,"queue:work","--slots=1","--max-jobs=1","--max-seconds=5","--json"],env))
assert worked["data"]["succeeded"] == 1
assert sql("SELECT count(*) FROM demo_work_receipts") == "1"
assert check([fixture,"weekly-run"],env) == "disabled"
sql("UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=2")
with ThreadPoolExecutor(max_workers=2) as runners:
    weekly_outcomes = list(runners.map(lambda _: check([fixture,"weekly-run"],env).split(),range(2)))
assert sorted(row[0] for row in weekly_outcomes) == ["already_dispatched","dispatched"], weekly_outcomes
assert weekly_outcomes[0][1:] == weekly_outcomes[1][1:] and weekly_outcomes[0][1] == utc_minute
assert weekly_outcomes[0][2] != outcomes[0][2]
for observer in ("weekly-status","weekly-identified-status"):
    assert check([fixture,observer,utc_minute],env).split() == ["recorded",*weekly_outcomes[0][1:]]
assert sql("SELECT count(*) FROM fw_jobs") == "2"
worked = json.loads(check([demo,"queue:work","--slots=1","--max-jobs=1","--max-seconds=5","--json"],env))
assert worked["data"]["succeeded"] == 1
assert sql("SELECT count(*) FROM demo_work_receipts") == "2"
assert check([fixture,"monthly-run"],env) == "disabled"
sql("UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=3")
with ThreadPoolExecutor(max_workers=2) as runners:
    monthly_outcomes = list(runners.map(lambda _: check([fixture,"monthly-run"],env).split(),range(2)))
assert sorted(row[0] for row in monthly_outcomes) == ["already_dispatched","dispatched"], monthly_outcomes
assert monthly_outcomes[0][1:] == monthly_outcomes[1][1:] and monthly_outcomes[0][1] == utc_minute
monthly_job = int(monthly_outcomes[0][2])
assert monthly_job not in (int(row[2]) for row in (outcomes[0], weekly_outcomes[0]))
for observer in ("monthly-status","monthly-identified-status"):
    assert check([fixture,observer,utc_minute],env).split() == ["recorded",*monthly_outcomes[0][1:]]
assert sql("SELECT count(*) FROM fw_jobs") == "3"
assert sql("SELECT count(*) FROM fw_schedule_receipts_v1 WHERE schedule_slot=3") == "1"
worked = json.loads(check([demo,"queue:work","--slots=1","--max-jobs=1","--max-seconds=5","--json"],env))
assert worked["data"]["succeeded"] == 1
assert sql(f"""
    SELECT count(*) FROM demo_work_receipts r JOIN demo_work_items i ON r.work_item_id=i.id
    JOIN fw_schedule_receipts_v1 s ON s.job_id=i.original_job_id
    WHERE s.schedule_slot=3 AND s.job_id={monthly_job}
""") == "1"
assert sql("SELECT count(*) FROM demo_work_receipts") == "3"
print("Verified local day, weekday and monthly rules against PostgreSQL. Competing runners committed and executed one receipt per schedule.")
