"""Negative compiler-artifact controls against the actual reviewed queue CMIs."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker = Path(sys.argv[1]).resolve()
includes = [flag for path in sys.argv[2:] for flag in ["-I", str(Path(path).resolve().parent)]]
with tempfile.TemporaryDirectory() as directory:
    for statement in [
        'let registry = Queue_bootstrap.registry',
        'let dispatch = Queue_native.dispatch',
        'let read = Queue_native.receipt_present',
        'let work = Queue_native.work_once',
        'let job = Queue_declaration.declare',
        'module Scaffold = Queue_scaffold\nlet write = Scaffold.write',
        'let claim = Queue_lifecycle.claim',
        'module S = Queue_storage.Columns.Job',
        'let submit = Queue_producer.submit',
        'let enter = Queue_producer.with_admission',
        'module B = Queue_producer.Batch\nlet append = B.run',
        'let listener = Queue_declaration.declare_event_job',
        'let enqueue = Queue_producer.enqueue',
        'let retry = Queue_producer.retry_exhausted',
        'let enqueue = Queue_producer.Chain.enqueue',
        'let inspect = Queue_producer.Chain.status_with_callbacks',
        'let find = Queue_producer.Chain.Catalog.find',
        'let prepare = Queue_storage.Chain.attach_with_callbacks',
        'let enqueue = Queue_producer.Job_batch.enqueue',
        'let cancel_batch = Queue_producer.Job_batch.cancel',
        'let retire_batch = Queue_producer.Job_batch.retire',
        'let advance_batch = Queue_storage.Job_batch.settle_member',
        'let cancel = Queue_producer.Chain.cancel',
        'let provision = Queue_storage.Chain.attach',
        'let submit = Queue_producer.submit_with_uniqueness',
        'module Unique = Queue_storage.Unique\nlet attach = Unique.attach',
        'let guard = Framework_db.Postgres.Work.guard',
        'let veto = Framework_db.Postgres.Work.rollback_veto',
        'module P = Queue_producer\nlet submit = P.submit',
        'let submit = Demo_work_submission.bind',
        'let table = Demo_work_tables.Item.table',
        'module Internal = Queue_producer__Queue_repository',
    ]:
        source = Path(directory) / "ordinary.ml"
        source.write_text(statement)
        subprocess.run(["ocamlc", "-bin-annot", "-c", *includes, str(source)], check=True)
        result = subprocess.run([checker, str(source.with_suffix(".cmt"))], capture_output=True, text=True)
        assert result.returncode and "restricted-module" in result.stderr, statement
    for name, source_text in [
        ("forged_cancellation", 'let a : Queue_producer.Chain.canceller = ()'),
        ("forged_job_batch", 'let p : Queue_producer.Job_batch.plan = []'),
        ("forged_batch_canceller", 'let c : Queue_producer.Job_batch.canceller = ()'),
        ("forged_batch_retirer", 'let c : Queue_producer.Job_batch.retirer = ()'),
        ("forged_batch_identifier", 'let id : Queue_declaration.Batch_key.id = "raw"'),
        ("forged_chain_plan", 'let p : Queue_producer.Chain.plan = []'),
        ("forged_chain_id", 'let id : Queue_declaration.Chain_key.id = "raw"'),
        ("forged_batch_plan", 'let p : Queue_producer.Batch.plan = []'),
        ("raw_occurrence", 'let f p w r = Queue_producer.Batch.run ~pool:p ~work:w ~registry:r ~occurrence:"raw"'),
        ("raw_key", 'let f p a w d v = Queue_producer.enqueue p a ~work:w "raw" ~delay:d v'),
        ("raw_delay", 'let f p a w k v = Queue_producer.enqueue p a ~work:w k ~delay:0L v'),
        ("forged_admission", 'let a : Queue_producer.admission = ()'),
        ("forged_job_id", 'let id : Queue_producer.job_id = 1L'),
        ("forged_scope", 'let scope : Queue_declaration.Uniqueness_scope.t = "raw"'),
        ("wrong_scope_input", 'let scope (x : bool) = assert false\n'
         'let job codec = Queue_declaration.declare_unique_job ~scope ~name:"fixture.unique" ~version:1 '
         '(codec : int Queue_declaration.Codec.t)'),
    ]:
        source = Path(directory) / f"{name}.ml"
        source.write_text(source_text)
        refused = subprocess.run(["ocamlc", "-c", *includes, str(source)], capture_output=True, text=True)
        assert refused.returncode and any(name in refused.stderr.partition("Error:")[2]
                                          for name in ("Queue_producer.", "Queue_declaration.")), name
print("Ordinary compiler policy rejected queue authority and its private repository")
