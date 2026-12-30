"""Check the offline contract through the same executable shipped to applications."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema


def verify(compiler, schema_file):
    compiler = Path(compiler).resolve(strict=True)
    schema = DiscoverySchema(json.loads(Path(schema_file).read_text()))
    with tempfile.TemporaryDirectory(prefix="framework-template-inspect-") as workspace:
        file = Path(workspace) / "PRIVATE-FILE.fwt"

        # Help is usable before a project exists and never opens its flag as a template.
        literal = file.parent / "--help=plain"
        literal.write_text("{% model Probe.t %}<p>PRIVATE</p>")
        for flag in ("-h", "--help", "--help=plain"):
            result = subprocess.run([compiler, flag], cwd=file.parent, capture_output=True, check=True)
            assert not result.stderr and b"PRIVATE" not in result.stdout
            assert b"--inspect --json TEMPLATE" in result.stdout and b"OCaml" in result.stdout
        compiled = subprocess.run([compiler, "--", literal.name], cwd=file.parent,
                                  capture_output=True, check=True)
        assert not compiled.stderr and b"PRIVATE" in compiled.stdout

        def invoke(*args, status=0):
            result = subprocess.run([compiler, "--inspect", "--json", *args], capture_output=True,
                                    timeout=5, check=False)
            assert result.returncode == status and not result.stderr, result
            assert result.stdout.endswith(b"\n") and result.stdout.count(b"\n") == 1
            assert len(result.stdout) < 262144
            for marker in (b"PRIVATE", str(file.parent).encode()):
                assert marker not in result.stdout, result.stdout
            value = json.loads(result.stdout)
            assert schema.accepts(value), value
            return value

        file.write_text("""{% model Contract.Model.t %}
{% if model.visible %}<p>é PRIVATE {{model.title}}</p>{% endif %}
{% for row in model.rows %}
{% for cell in row.cells %}<p><a href="{{cell.url}}">{{row.title}}</a></p>{% endfor %}
{% endfor %}
{% for row in model.other %}<p>{{row.title}}</p>{% endfor %}
""", encoding="utf-8")
        result = invoke(file)
        assert result == invoke(file)
        data = result["data"]
        assert data["model"] == {"name":"Contract.Model.t", "line":1, "column":10}
        assert data["type_check"] == "deferred_to_ocaml"
        uses = data["uses"]
        assert [(u["context"], u["path"], u["line"], u["column"]) for u in uses] == [
            ("condition","model.visible",2,7), ("text","model.title",2,39),
            ("list","model.rows",3,15), ("list","row.cells",4,16), ("safe_url","cell.url",4,42),
            ("text","row.title",4,56), ("list","model.other",6,15), ("text","row.title",6,34)]
        outer, inner, sibling = [u["item"] for u in uses if u["context"] == "list"]
        assert [(i["name"], i["line"], i["column"]) for i in (outer, inner, sibling)] == [
            ("row",3,8), ("cell",4,8), ("row",6,8)]
        assert len({outer["id"], inner["id"], sibling["id"], 0}) == 4
        assert [u["binding_id"] for u in uses] == [
            0, 0, 0, outer["id"], inner["id"], outer["id"], 0, sibling["id"]]

        file.write_bytes(b"{% model Missing.t %}<p>{{model.unknown}}</p>")
        assert invoke(file)["data"]["uses"][0]["path"] == "model.unknown"
        old = subprocess.run([compiler, file], capture_output=True, check=True)
        # Capture of this source compiled at 223ee2c with the basename "stdin".
        normalized = old.stdout.replace(b'"PRIVATE-FILE.fwt"', b'"stdin"')
        assert hashlib.sha256(normalized).hexdigest() == (
            "a70132f1bb59f0ec1e58167c6b03cf2aa7028e4e3aca5940810592212412bff7")
        assert not old.stderr
        file.write_bytes(b"{% model Missing.t %}\n<p>PRIVATE {{unknown.data}}</p>")
        error = invoke(file, status=2)["error"]
        assert (error["code"], error["line"], error["column"]) == ("invalid_template", 2, 14)
        old = subprocess.run([compiler, file], capture_output=True)
        assert old.returncode == 2 and not old.stdout and b":2:14:" in old.stderr

        # Interpolation and whitespace text each consume a node. Use adjacent
        # fields on each line to reach the parser cap without extra text nodes.
        lines = [b"{{model.x}}" * 90 for _ in range(11)]
        file.write_bytes(b"{% model M.t %}\n<p>" + b"\n".join(lines + [b"{{model.x}}" * 22]) + b"</p>")
        assert len(invoke(file)["data"]["uses"]) == 1012

        file.write_bytes(b"x" * 32769)
        assert invoke(file, status=2)["error"]["message"] == "byte limit exceeded"
        file.unlink()
        assert invoke(file, status=2)["error"]["code"] == "input_unreadable"
        assert invoke(status=2)["error"]["code"] == "invalid_arguments"
        assert invoke(file, file, status=2)["error"]["code"] == "invalid_arguments"


if __name__ == "__main__":
    verify(*sys.argv[1:])
