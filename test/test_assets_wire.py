"""Run the starter on loopback with an owned asset tree and the normal listener."""

import argparse
from contextlib import contextmanager
from http.client import HTTPConnection
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import tempfile


def request(port, path, method="GET", fields=()):
    connection = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        connection.putrequest(method, path)
        for name, value in fields:
            connection.putheader(name, value)
        connection.endheaders()
        response = connection.getresponse()
        return response.status, response.headers, response.read()
    finally:
        connection.close()


def command(binary, root, mode):
    return [binary, root, mode]


@contextmanager
def serve(binary, root, mode):
    env = dict(os.environ, FRAMEWORK_ENV="test")
    process = subprocess.Popen(command(binary, root, mode), env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
    try:
        assert select.select([process.stdout], [], [], 6)[0], "missing starter readiness"
        line = process.stdout.readline()
        ready = re.fullmatch(r"LISTENING 127\.0\.0\.1:(\d+)\n", line)
        assert ready, "starter failed to bind"
        yield int(ready[1])
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        process.stdout.close()
        process.stderr.close()


def refused(binary, root, expected, *, mode="production", env="test"):
    result = subprocess.run(command(binary, root, mode), env=dict(os.environ, FRAMEWORK_ENV=env),
                            capture_output=True, text=True, timeout=8)
    assert (result.returncode, result.stdout, result.stderr) == (2, "", expected + "\n")


def published(port, name, mime, expected):
    code, headers, body = request(port, "/build/" + name)
    assert code == 200 and body == expected
    assert headers["Content-Type"] == mime and headers["X-Content-Type-Options"] == "nosniff"
    assert int(headers["Content-Length"]) == len(body)
    assert headers.get_all("Cache-Control") == ["public, no-cache"]
    validator = '"' + hashlib.sha256(expected).hexdigest() + '"'
    assert headers.get_all("ETag") == [validator]
    with socket.create_connection(("127.0.0.1", port), timeout=5) as connection:
        connection.sendall((f"HEAD /build/{name} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                            "Connection: close\r\n\r\n").encode("ascii"))
        with connection.makefile("rb") as stream:
            head, end, body = stream.read(16384).partition(b"\r\n\r\n")
    assert head.startswith(b"HTTP/1.1 200 OK\r\n") and end and not body
    fields = head.lower().split(b"\r\n")
    assert f"content-type: {mime}".encode() in fields
    assert f"content-length: {headers['Content-Length']}".encode() in fields
    assert f"etag: {validator}".encode() in fields
    return validator


def conditional(port, path, validator, expected):
    ows = '"no",\t' + validator
    exact_tags = ['"miss"'] * 31 + [validator]
    exact_bytes = validator + ',"' + 'x' * (4096 - len(validator) - 3) + '"'
    for values in ([validator], ["W/" + validator], [ows], ["*"], ['"a,b"', 'W/' + validator],
                   [",".join(exact_tags)], [exact_bytes], ['"with\\backslash",,' + validator],
                   ['""', validator], ['"\x80"', validator]):
        actual = [("If-None-Match", value) for value in values]
        for method in ("GET", "HEAD"):
            with socket.create_connection(("127.0.0.1", port), timeout=5) as socket_:
                headers = "".join(f"iF-NoNe-MaTcH: {value}\r\n" for _, value in actual)
                socket_.sendall((f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                                 f"{headers}Connection: close\r\n\r\n").encode("latin-1"))
                with socket_.makefile("rb") as stream:
                    head, end, body = stream.read(4096).partition(b"\r\n\r\n")
            assert head.startswith(b"HTTP/1.1 304 Not Modified\r\n") and end and not body, (method, values)
            lines = head.lower().split(b"\r\n")
            assert f"etag: {validator}".encode() in lines and b"cache-control: public, no-cache" in lines
            assert b"x-content-type-options: nosniff" in lines and b"x-frame-options: deny" in lines
            assert any(line.startswith(b"content-security-policy: default-src 'none'") for line in lines)
            assert not any(line.startswith((b"content-length:", b"transfer-encoding:", b"content-type:", b"set-cookie:")) for line in lines)

    for values in (['"unrelated"'], [], [""], [validator + ",bogus"], ["W/ " + validator],
                   [validator + ',"unterminated'], ['w/' + validator], ['*', validator], ['*,*'],
                   [",".join(exact_tags + ['"extra"'])], [exact_bytes + "x"], [exact_bytes[:-1] + 'x"'],
                   [validator, exact_bytes.split(",", 1)[1][:-1] + 'x"']):
        headers = [("If-None-Match", value) for value in values]
        assert request(port, path, fields=headers)[::2] == (200, expected), values
        code, meta, body = request(port, path, "HEAD", headers)
        assert code == 200 and body == b"" and meta["Content-Length"] == str(len(expected)), values
    assert request(port, path, "POST", [("If-None-Match", "*")])[0] == 405
    assert request(port, "/build/unlisted.js", fields=[("If-None-Match", "*")])[0] == 404
    code, meta, _ = request(port, "/", fields=[("If-None-Match", "*")])
    assert code == 200 and meta["ETag"] is None and meta["Cache-Control"] == "no-store"


def check_page(port, javascript, css):
    code, headers, html = request(port, "/")
    assert code == 200
    assert b'type="module"' in html and f'src="/build/{javascript}"'.encode() in html
    assert f'href="/build/{css}"'.encode() in html
    policy = headers["Content-Security-Policy"]
    for directive in ("default-src 'none'", "base-uri 'none'", "form-action 'self'",
                      "script-src 'self'", "worker-src 'none'"):
        assert directive in policy
    assert "unsafe-inline" not in policy and "unsafe-eval" not in policy
    assert "connect-src" not in policy
    code, headers, html = request(port, "/plain")
    assert code == 200 and b"<script" not in html
    assert "script-src" not in headers["Content-Security-Policy"]


def synthetic(binary, root):
    manifest = root / ".vite/manifest.json"
    assets = root / "assets"
    static = root / "static"
    for path in (manifest.parent, assets, static):
        path.mkdir(parents=True)
    refused(binary, root, "Missing asset manifest")
    data = {"src/main.js": {"file": "assets/main-0000aa00.js", "isEntry": True,
                           "css": ["assets/main-0000bb00.css"], "assets": ["assets/demo-0000cc00.png"]}}
    manifest.write_text('{"src/main.js":{"file":"../escape.js"}}')
    refused(binary, root, "Invalid asset manifest")
    manifest.write_text(json.dumps(data))
    refused(binary, root, "Stale asset manifest")
    script = assets / "main-0000aa00.js"
    style = assets / "main-0000bb00.css"
    image = assets / "demo-0000cc00.png"
    plain = static / "plain.css"
    unlisted = assets / "other.js"
    outside = root.parent / "outside.js"
    contents = {script: b"document.title = 'bundled';", style: b"body { color: navy; }",
                image: b"\x89PNG\r\n\x1a\nasset fixture", plain: b"small { color: black; }",
                unlisted: b"private build input"}
    for path, body in contents.items():
        path.write_bytes(body)
    outside.write_bytes(contents[script])
    script.unlink()
    script.symlink_to(outside)
    refused(binary, root, "Invalid asset artifact")
    script.unlink()
    os.link(outside, script)
    refused(binary, root, "Invalid asset artifact")
    script.unlink()
    script.write_bytes(b"x" * (512 * 1024 + 1))
    refused(binary, root, "Asset bundle too large")
    exact_file = b"x" * (512 * 1024)
    script.write_bytes(exact_file)
    exact_manifest = json.dumps(data).ljust(65536)
    manifest.write_text(exact_manifest + " ")
    refused(binary, root, "Invalid asset manifest")
    manifest.write_text(exact_manifest)
    with serve(binary, root, "production") as port:
        published(port, "assets/main-0000aa00.js", "text/javascript; charset=utf-8", exact_file)
    script.write_bytes(contents[script])
    root_alias = root.parent / "root-alias"
    root_alias.symlink_to(root, target_is_directory=True)
    refused(binary, root_alias, "Invalid asset manifest")
    shadow = assets / "shadow"
    shadow.mkdir()
    (shadow / script.name).write_bytes(b"another build output")
    (assets / "nested").symlink_to(shadow, target_is_directory=True)
    entry = data["src/main.js"]
    entry["file"] = "assets/nested/" + script.name
    manifest.write_text(json.dumps(data))
    refused(binary, root, "Invalid asset artifact")
    entry["file"] = "assets/" + script.name
    data["src/main.js"]["isEntry"] = False
    manifest.write_text(json.dumps(data))
    refused(binary, root, "Missing frontend entry")
    data["src/main.js"]["isEntry"] = True
    manifest.write_text(json.dumps(data))
    refused(binary, root, "Local listener unavailable", env="production")
    with serve(binary, root, "production") as port:
        check_page(port, "assets/main-0000aa00.js", "assets/main-0000bb00.css")
        validator = published(port, "assets/main-0000aa00.js", "text/javascript; charset=utf-8", contents[script])
        conditional(port, "/build/assets/main-0000aa00.js", validator, contents[script])
        published(port, "assets/main-0000bb00.css", "text/css; charset=utf-8", contents[style])
        published(port, "assets/demo-0000cc00.png", "image/png", contents[image])
        published(port, "static/plain.css", "text/css; charset=utf-8", contents[plain])
        for path in ("/build/assets/other.js", "/build/.vite/manifest.json", "/build/outside.js",
                     "/build/assets/../outside.js"):
            assert request(port, path)[0] in (400, 404)
        code, headers, _ = request(port, "/build/assets/main-0000aa00.js", "POST")
        assert code == 405 and headers["Allow"] == "GET, HEAD"
        # Delivery uses the reviewed startup snapshot after publication.
        script.write_bytes(b"changed after startup")
        published(port, "assets/main-0000aa00.js", "text/javascript; charset=utf-8", contents[script])
    with serve(binary, root, "production") as port:
        revised = published(port, "assets/main-0000aa00.js", "text/javascript; charset=utf-8", b"changed after startup")
        assert revised != validator
        code, meta, body = request(port, "/build/assets/main-0000aa00.js", fields=[("If-None-Match", validator)])
        assert (code, meta["ETag"], body) == (200, revised, b"changed after startup")
    print("Asset snapshot, cache revalidation, bounded conditions, secure framing, GET and HEAD verified.")


def static_only(binary, root):
    static = root / "static"
    static.mkdir(parents=True)
    refused(binary, root, "Missing static asset", mode="static")
    css = b"small { color: black; }"
    (static / "plain.css").write_bytes(css)
    with serve(binary, root, "static") as port:
        code, headers, html = request(port, "/")
        assert code == 200 and b'href="/build/static/plain.css"' in html
        assert b"<script" not in html and "script-src" not in headers["Content-Security-Policy"]
        published(port, "static/plain.css", "text/css; charset=utf-8", css)
    print("Static-only starter path verified without a Vite manifest.")


def actual_vite(binary, root, frontend, cache, chrome):
    shutil.copytree(frontend, root, ignore=shutil.ignore_patterns("node_modules", "dist", "dist-dev"))
    npm = ["npm", "--cache", cache] if cache else ["npm"]
    subprocess.run([*npm, "ci", "--offline", "--ignore-scripts", "--no-audit"], cwd=root, check=True, timeout=90)
    for mode, target, dist in (
        ("development", "build:dev", "dist-dev"), ("production", "build", "dist"),
    ):
        subprocess.run([*npm, "run", target], cwd=root, check=True, timeout=90)
        output = root / dist
        manifest = json.loads((output / ".vite/manifest.json").read_text())
        entry = manifest["src/main.js"]
        js, css = entry["file"], entry["css"][0]
        [lazy_key] = entry["dynamicImports"]
        lazy = manifest[lazy_key]["file"]
        if mode == "production":
            assert re.fullmatch(r"assets/main-[A-Za-z0-9_-]{8,64}\.js", js)
        else:
            assert js == "assets/main.js"
        with serve(binary, output, mode) as port:
            check_page(port, js, css)
            published(port, js, "text/javascript; charset=utf-8", (output / js).read_bytes())
            published(port, css, "text/css; charset=utf-8", (output / css).read_bytes())
            published(port, lazy, "text/javascript; charset=utf-8", (output / lazy).read_bytes())
            if chrome:
                profile = root / (mode + "-chrome")
                result = subprocess.run([chrome, "--headless", "--disable-background-networking",
                                         "--disable-component-update", "--disable-sync", "--no-proxy-server",
                                         "--no-first-run", "--no-default-browser-check",
                                         "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
                                         f"--user-data-dir={profile}", "--virtual-time-budget=5000", "--dump-dom",
                                         f"http://127.0.0.1:{port}/"], capture_output=True, timeout=30)
                assert result.returncode == 0, f"{mode} browser exited with {result.returncode}"
                assert b'data-assets="ready"' in result.stdout, f"{mode} lazy module did not mark the page ready"
        print(f"Vite {mode} output loaded through HTTP" + (" and executed in Chrome." if chrome else "."))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--frontend", type=Path)
    parser.add_argument("--npm-cache")
    parser.add_argument("--chrome")
    parser.add_argument("--directory-swap", type=Path)
    options = parser.parse_args()
    binary = options.binary.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="fw-assets-") as temporary:
        root = Path(temporary)
        synthetic(binary, root / "fixture")
        static_only(binary, root / "static-only")
        if options.directory_swap:
            swapped = root / "swapped"
            swapped.mkdir()
            subprocess.run([options.directory_swap.resolve(strict=True), swapped], check=True, timeout=10)
        if options.frontend:
            actual_vite(binary, root / "frontend", options.frontend, options.npm_cache, options.chrome)
