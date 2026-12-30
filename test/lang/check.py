"""Reject invalid catalogs before emitting source and type-check callers."""
import subprocess
import sys
import tempfile
from pathlib import Path

tool, compiler, core, lang = map(Path, sys.argv[1:])
with tempfile.TemporaryDirectory() as directory:
    first = Path(directory) / "en.json"
    second = Path(directory) / "other.json"

    def reject(source, other=None, tag="de"):
        first.write_text(source)
        args = [tool, "en", first]
        if other is not None:
            second.write_text(other)
            args.extend([tag, second])
        result = subprocess.run(args, capture_output=True, timeout=10)
        assert result.returncode == 1 and not result.stdout, (args, result)

    for bad in ['{}', '{"a":42}', '{"a":"a","a":"b"}', '{"type":"x"}',
                '{"a.b":"a","a_b":"b"}', '{"a":"{match}"}', '{"a":"{bad"}',
                '{"a#other":"x"}', '{"a":"x","a#one":"o","a#other":"y"}',
                '{"a":"{x} {x,number}"}', '{"x);exit":"oops"}', ' ' * 65537]:
        reject(bad)
    reject('{"a":"{name}"}', '{"a":"Hallo"}')
    reject('{"a":"Hello"}', '{"b":"Hallo"}')
    reject('{"a":"Hello"}', '{"a":"Hallo"}', 'EN')

    def compile_call(expr):
        source = Path(directory) / "call.ml"
        source.write_text("module L = Dune__exe__Lang\nlet f locale : string = L." + expr)
        return subprocess.run([compiler, "-I", core.parent, "-I", lang.parent,
                               "-c", source], capture_output=True, timeout=10)

    ok = compile_call('welcome locale ~name:"A" ~total:3')
    assert ok.returncode == 0, ok.stderr
    for bad in ['missing locale', 'welcome locale ~name:1 ~total:3',
                'minutes locale ~count:"5"', 'welcome locale ~name:"A"']:
        assert compile_call(bad).returncode != 0, bad
