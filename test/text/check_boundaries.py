"""Compile public consumers with positive controls for each text boundary."""
from pathlib import Path
import subprocess
import sys
import tempfile


compiler, *interfaces = sys.argv[1:]
directories = [str(Path(cmi).resolve().parent) for cmi in interfaces]
boundaries = {
    "path": "Framework_core.Safe_url.of_string VALUE",
    "password": "Framework_crypto.Password.input VALUE",
    "SQL identifier": "Framework_db.Query.table VALUE",
    "SQL text value": "Framework_db.Sql_type.Adapter.accepts (Framework_db.Sql_type.text ()) VALUE",
}

with tempfile.TemporaryDirectory(prefix="framework-text-types-") as directory:
    source = Path(directory) / "consumer.ml"
    command = [compiler, "-i", "-nocwd", "-alias-deps", "-w", "+8+74", "-warn-error", "+8+74"]
    for include in dict.fromkeys(directories):
        command += ["-I", include]

    def infer(type_, expression, value):
        source.write_text(f"let use (value : {type_}) = {expression.replace('VALUE', value)}\n")
        return subprocess.run(command + [source.name], cwd=directory, capture_output=True, text=True, timeout=15)

    for name, expression in boundaries.items():
        accepted = infer("string", expression, "value")
        assert accepted.returncode == 0, (name, accepted.stderr)
        converted = infer("Framework_text.t", expression, "(Framework_text.to_string value)")
        assert converted.returncode == 0, (name, converted.stderr)
        refused = infer("Framework_text.t", expression, "value")
        assert refused.returncode != 0, name
        assert "Framework_text.t" in refused.stderr and "string" in refused.stderr, (name, refused.stderr)

print("Opaque display text refused by four domain inputs. All explicit conversion controls compiled.")
