"""Compile the documented pure workflow. PostgreSQL has a separate integration test."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def run(directory, *args):
    return subprocess.run(args, cwd=directory, capture_output=True, text=True, timeout=20)


def compile_example(compiler, source):
    _, interface, implementation = re.findall(r"```ocaml\n(.*?)\n```", source, re.S)
    # A test-only fixture supplies snapshots from inside the sealed module.
    signature, repository = interface.split("\nend\n", 1)
    assert "val close : pool:" in repository
    program = signature + """
  val snapshots : state list
end = struct
""" + implementation + """
  let snapshots =
    let pending = {ticket_id=42L; job_id=91L} in
    [Open (Ticket 42L); Closing pending; Closed (Confirmed pending)]
end

open Workflow
let () =
  let outcomes = List.map (fun s -> label s, Option.is_some (action s)) snapshots in
  assert (outcomes = ["Open",true; "Closing",false; "Closed · Receipt ready",false])

(* An open snapshot can be reused. Only the transaction chooses a winner. *)
let reuse (t : open_ticket) = close t, close t
"""
    invalid = [
        ("let forge (r : receipt) = Closed r", "private"),
        ("let stale (r : receipt) = close r", "open_ticket"),
        ("let repeat (p : pending) = close p", "open_ticket"),
        ("let incomplete = function Open _ -> true | Closed _ -> false", "partial-match"),
    ]
    with tempfile.TemporaryDirectory() as work:
        src = Path(work, "example.ml")
        flags = [compiler, "-color", "never", "-w", "+8+74", "-warn-error", "+8+74"]
        src.write_text(program)
        result = run(work, *flags, "-o", "example.byte", src.name)
        if result.returncode:
            raise RuntimeError(result.stderr)
        run(work, "./example.byte").check_returncode()
        for expression, reason in invalid:
            src.write_text(program + "\n" + expression + "\n")
            result = run(work, *flags, "-c", src.name)
            if not result.returncode or reason not in result.stderr:
                raise AssertionError((expression, result.stderr))


if __name__ == "__main__":
    compile_example(sys.argv[1], Path(sys.argv[2]).read_text())
