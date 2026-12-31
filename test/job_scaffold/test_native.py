"""Exercise a generated authenticated starter and its native job on an owned cluster."""
import json, os, subprocess, sys, tempfile, time
from pathlib import Path
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path[:0] = [str(ROOT/'test'), str(ROOT/'test/application_skeleton')]
from test_generator import repin
from test_account_catalog import require_owned_environment, psql

def execute(app, *args, code=0, **settings):
    env = {k:v for k,v in os.environ.items() if not k.startswith('FRAMEWORK_')}
    env.update(FRAMEWORK_ENV='test')
    env.update(settings)
    proc = subprocess.run(args, cwd=app, env=env, text=True, capture_output=True, timeout=120)
    assert proc.returncode == code, (args[0], proc.returncode, proc.stderr[-900:])
    return proc.stdout

def database(app):
    require_owned_environment()
    def uri(user):
        return 'postgresql:///?'+urlencode(dict(host=os.environ['FRAMEWORK_TEST_SOCKET'],dbname='framework_test',user=user))
    cli = app/'_build/default/bootstrap/main.exe'
    producer = app/'_build/default/probe/native_dispatch.exe'
    execute(app,cli,'migrate','--json',FRAMEWORK_MIGRATION_DATABASE_URL=os.environ['FRAMEWORK_TEST_MIGRATION_URI'])
    for role in ('framework_owner_notes','framework_queue_worker'):
        psql('ADMIN',f'CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}')
    psql('MIGRATION',(app/'config/native-job-grants.sql').read_text())
    psql('MIGRATION','CREATE TABLE effects(id bigint PRIMARY KEY); GRANT INSERT,SELECT ON effects TO framework_queue_worker')
    assert psql('ADMIN',"""SELECT NOT has_table_privilege('framework_owner_notes','effects','INSERT')
        AND NOT has_table_privilege('framework_queue_worker','fw_jobs','INSERT')
        AND NOT has_column_privilege('framework_owner_notes','fw_native_receipts','work_item_id','INSERT')""") == 't'
    def submit(*args):
        return execute(app,producer,*args,FRAMEWORK_OWNER_NOTES_DATABASE_URL=uri('framework_owner_notes'))
    def work(**settings):
        return execute(app,cli,'queue:work','ping','1',FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri('framework_queue_worker'),**settings)
    def counts():
        return psql('MIGRATION','SELECT (SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM fw_native_items),(SELECT count(*) FROM fw_native_receipts),(SELECT count(*) FROM effects)')
    submit('rollback')
    assert counts()=='0|0|0|0'
    key = submit('commit').strip()
    assert counts()=='1|1|0|0'
    assert 'done' in work() and 'empty' in work()
    submit('status',key)
    assert counts()=='1|1|1|1'
    submit('standalone')
    # Fail after the effect insert. The receipt and effect must roll back together.
    psql('MIGRATION','REVOKE INSERT (work_item_id) ON fw_native_receipts FROM framework_queue_worker')
    work(code=4)
    assert counts()=='2|2|1|1'
    psql('MIGRATION','GRANT INSERT (work_item_id) ON fw_native_receipts TO framework_queue_worker')
    time.sleep(31)  # The real worker lease is 30 seconds.
    assert 'done' in work() and 'empty' in work() and counts()=='2|2|2|2'
    print('Native dispatch, rollback veto, duplicate, receipt, worker and separate roles passed.')

def register(app, profile):
    cli=app/'_build/default/bootstrap/main.exe'
    def inspect():
        execute(app,'dune','build','-j','1','--root','.','--profile',profile,'@all','@runtest')
        return json.loads(execute(app,cli,'inspect','--json'))['data']
    empty=inspect()
    assert not empty['jobs'] and not any(c['name']=='queue:work' for c in empty['commands'])
    jobs=app/'app/jobs/app_jobs.ml'
    source=jobs.read_text().replace('let native : Queue_native.job list = []','''open Framework_db
let effects = Query.table "effects"
let id = Query.column effects "id" Sql_type.int64
let insert = Query.insert effects ~params:(Sql_type.scalar Sql_type.int64)
  [Query.set id (Query.param Sql_type.int64)] ~returning:(Query.field id)
let ping = Queue_native.job ~name:"ping" ~version:1
  ~handle:(fun access ~operation_id:_ ~job_id ->
    Result.map ignore (Postgres.Work.find access insert job_id))
let other = Queue_native.job ~name:"other" ~version:1
  ~handle:(fun _ ~operation_id:_ ~job_id:_ -> Ok ())
let unregistered = Queue_native.job ~name:"ping" ~version:1
  ~handle:(fun _ ~operation_id:_ ~job_id:_ -> Ok ())
let native = [ping;other]''')
    jobs.write_text(source)
    probe=app/'probe'
    probe.mkdir()
    (probe/'native_dispatch.ml').write_bytes((HERE/'native_dispatch.ml').read_bytes())
    (probe/'dune').write_text('(executable (name native_dispatch) (libraries app_jobs framework-db framework-queue.producer eio_main caqti-eio))\n')
    repin(app)
    info=inspect()
    assert sorted(j['name'] for j in info['jobs'])==['other','ping']
    assert [c['effect'] for c in info['commands'] if c['name']=='queue:work']==['database_write']
    assert [m['name'] for m in info['migrations'][len(empty['migrations']):]]==['create_native_jobs']
    return jobs, source

def check(app):
    execute(app.parent,'dsprout',app.name,'--authenticated')
    cli=app/'_build/default/bootstrap/main.exe'
    profile = os.environ.get('NATIVE_JOB_TEST_PROFILE','dev')
    jobs, source = register(app, profile)
    subprocess.run([sys.executable,'-B',ROOT/'test/with_postgres.py','--owned-tree',sys.executable,'-B',__file__,app],check=True)
    jobs.write_text(source.replace('let native = [ping;other]', 'let native = [ping;ping]'))
    execute(app,'dune','build','--root','.','--profile',profile,'bootstrap/main.exe')
    execute(app,cli,'inspect','--json',code=2)

if __name__=='__main__':
    if len(sys.argv)>1:
        database(Path(sys.argv[1]))
    else:
        with tempfile.TemporaryDirectory(prefix='native-job-') as tmp:
            check(Path(tmp).resolve()/'native-probe')
