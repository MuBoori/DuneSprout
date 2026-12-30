from pathlib import Path
import subprocess
import sys
import tempfile

checker = Path(sys.argv[1]).resolve()
flags = [flag for path in sys.argv[2:] for flag in ("-I", str(Path(path).resolve().parent))]
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory)/"ordinary.ml"
    for code, deny in [("let slots = 2",False),("module S = Demo_report_service",True),
                       ("module A = Demo_application_jobs",True),
                       ("module R = Demo_report_service__Report_repository",True)]:
        source.write_text(code)
        subprocess.run(["ocamlc", "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74",
                        "-c", *flags, str(source)], check=True)
        result = subprocess.run([checker, str(source.with_suffix(".cmt"))], capture_output=True, text=True)
        assert ((result.returncode == 1 and "restricted-module" in result.stderr)
                if deny else result.returncode == 0), code
