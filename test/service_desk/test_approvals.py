"""Only Workflow.run can construct an approval for the chosen rules."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

RULE = """
module Rule = struct
  type state = int
  type action = Close
  type target = int
  let target id = id
  let actions _ = [Close]
  let equal_target = Int.equal
  let equal_action Close Close = true
end
module Ticket = Workflow.Make(Rule)
let write (a : Ticket.approval) = a.offer.target
"""

with tempfile.TemporaryDirectory() as directory:
    def compile_file(name):
        return subprocess.run([sys.argv[1], "-color", "never", "-c", name], cwd=directory,
                              text=True, capture_output=True, timeout=20)

    for source in sys.argv[3:]:
        shutil.copy(source, directory)
        compile_file(Path(source).name).check_returncode()
    case = Path(directory, "consumer.ml")
    guide = Path(sys.argv[2]).read_text()
    example = re.findall(r"```ocaml\n(.*?)\n```", guide, re.S)[0]
    # Change the rule only, leaving the page and POST handler intact.
    modified = example.replace("Open -> [Close; Cancel]", "Open -> [Cancel]")
    if modified == example:
        raise AssertionError("missing example rule")
    probe = """
let () =
  let check revision expected =
    let state : Rule.state = {id=1L; revision; status=Duplicate} in
    let writes = ref 0 in
    let offered = buttons ~form:(fun a _ -> a) state in
    let result = submit ~load:(fun _ -> Ok (Some state)) ~write:(fun _ -> incr writes; Ok ())
        ~target:(Rule.target state) ~action:Rule.Reopen in
    if expected then assert (offered = [Rule.Reopen] && result = Ok () && !writes = 1)
    else assert (offered = [] && result = Error `Denied && !writes = 0) in
  check (Int64.pred Int64.max_int) true;
  check Int64.max_int false;
  let t : Rule.state = {id=1L; revision=2L; status=Open} in
  let page = buttons ~form:(fun a _ -> a) t in
  let post a = submit ~load:(fun _ -> Ok (Some t)) ~write:(fun _ -> Ok ())
      ~target:(Rule.target t) ~action:a in
  assert (post Rule.Cancel = Ok () && post Rule.Reopen = Error `Denied);
  match Sys.argv.(1) with
  | "enabled" -> assert (page = [Rule.Close; Rule.Cancel] && post Rule.Close = Ok ())
  | "disabled" -> assert (page = [Rule.Cancel] && post Rule.Close = Error `Denied)
  | _ -> assert false
"""
    for source, label in [(example, "enabled"), (modified, "disabled")]:
        case.write_text("module Framework_core = struct module Workflow = Workflow end\n" +
                        source + probe)
        subprocess.run([sys.argv[1], "-o", "guide.byte", "workflow.cmo", case.name],
                       cwd=directory, check=True, timeout=20)
        subprocess.run(["./guide.byte", label], cwd=directory, check=True, timeout=20)
    case.write_text(RULE)
    compile_file(case.name).check_returncode()
    for code, message in [
        ("let forge offer = write {offer; state=42}", "private"),
        ("let fake (o : Ticket.offer) : Ticket.offer = {target=42; action=o.action}", "private"),
        ("let stale = write (List.hd (Ticket.offers 42))", "approval"),
        ("let change (a : Ticket.approval) = write {a with state=43}", "private"),
    ]:
        case.write_text(RULE + code)
        proc = compile_file(case.name)
        if not proc.returncode or message not in proc.stderr:
            raise AssertionError((code, proc.stderr))
