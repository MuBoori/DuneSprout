"""Exercise the same compiler executable used by application Dune rules."""

from pathlib import Path
import subprocess
import sys
import tempfile


def verify(compiler):
    with tempfile.TemporaryDirectory(prefix="framework-template-") as temp:
        path = Path(temp) / "page.fwt"

        def compile(source):
            path.write_bytes(source)
            return subprocess.run([compiler, path], capture_output=True, check=False, timeout=5)

        sample = b"""{% model Model.t %}
<h1>Hello "{{ model.name }}"!</h1>
{% if model.visible %}<div>
{% for item in model.items %}<p><a href="{{ item.link }}">Go {{ item.label }}!</a></p>{% endfor %}
</div>{% else %}<p>Empty</p>{% endif %}
"""
        first = compile(sample)
        assert first.returncode == 0 and not first.stderr, first.stderr
        assert first.stdout == compile(sample).stdout
        assert str(path.parent).encode() not in first.stdout
        assert b"unordered_list" in first.stdout

        fixed = compile(b"{% model Model.t %}<h1>Title</h1><div><p>First</p><p>Second</p></div>")
        assert fixed.returncode == 0 and b"List.concat" not in fixed.stdout
        assert b'[V.p [V.text "First";\n];\nV.p [V.text "Second";' in fixed.stdout
        conditional = compile(b"{% model Model.t %}{% if model.on %}<p>On</p>{% endif %}")
        assert conditional.returncode == 0 and b"List.concat" not in conditional.stdout
        assert first.stdout.count(b"List.concat") == 1

        assert compile(b"{% model Model.t %}<p>{{ model.perform }}</p>").returncode == 0
        for newline in (b"\n", b"\r\n"):
            header = b"{% model Model.t %}" + newline
            assert compile(header + b" " * 1024 + newline).returncode == 0
            long = compile(header + b" " * 1025 + newline)
            assert long.stderr == b"page.fwt:2:1025: line byte limit exceeded\n"

        negatives = [
            (b"<p>{{{ model.name }}}</p>", b"2:6"),
            (b'<p onclick="run()">Text</p>', b"2:1"),
            (b'<p><script>Text</script></p>', b"2:4"),
            (b'<p><a href="javascript:bad">Text</a></p>', b"2:13"),
            (b'<p><a href="{{model.link}}" title="extra">Text</a></p>', b"2:27"),
            (b"<p>{{ unknown.field }}</p>", b"2:7"),
            (b"<p>{{ model.name |> helper }}</p>", b"2:7"),
            (b"{% for model in model.items %}<p>Item</p>{% endfor %}", b"2:8"),
            (b"{% for item in model.items %}{% for item in item.children %}{% endfor %}{% endfor %}", b"2:37"),
            (b"<p>Mismatch</div>", b"2:12"),
            (b"<p>Mismatch{% </p> %}", b"2:12"),
            (b"<p>\xff</p>", b"2:4"),
        ]
        for bad, position in negatives:
            result = compile(b"{% model Model.t %}\n" + bad)
            assert result.returncode == 2 and not result.stdout, (bad, result)
            assert result.stderr.startswith(b"page.fwt:" + position + b":"), (bad, result.stderr)

        header = b"{% model Model.t %}\n"
        sized = header + b" " * (1024 - len(header) - 1) + b"\n" + (b" " * 1023 + b"\n") * 31
        assert len(sized) == 32768
        for bounded in (sized, header + b"<div>" * 24 + b"</div>" * 24,
                        header + b"<p>x</p>\n" * 512):
            assert compile(bounded).returncode == 0
        for oversized, diagnostic in [
            (sized + b" ", b"byte limit exceeded"),
            (header + b" " * 1025, b"line byte limit exceeded"),
            (header + b"<div>" * 25 + b"</div>" * 25, b"nesting limit exceeded"),
            (header + b"<p>x</p>\n" * 513, b"node limit exceeded"),
        ]:
            result = compile(oversized)
            assert result.returncode == 2 and not result.stdout, result
            assert diagnostic in result.stderr, result.stderr



if __name__ == "__main__":
    verify(sys.argv[1])
