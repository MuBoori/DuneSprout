"""Offline checks for inputs.py and build_native.py. No engine is contacted.

A recording fake engine stands in for engine.Engine. It answers the calls these
modules make and fails the test on any bind mount or missing `--pull=never`.
"""
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import build_native  # noqa: E402
import engine as engine_module  # noqa: E402
import inputs  # noqa: E402

ROOT = HERE.parents[1]
FAILURES = []
IMAGE = "sha256:" + "ab" * 32


def check(condition, description):
    print(("ok   " if condition else "FAIL ") + description)
    if not condition:
        FAILURES.append(description)


def raises(call, kind):
    try:
        call()
    except kind as error:
        return error
    return None


class Result:
    def __init__(self, returncode=0, stdout="", stderr=""):
        self.returncode, self.stdout, self.stderr = returncode, stdout, stderr


class FakeEngine:
    """Records calls; `volumes` maps name -> labels; `fail` maps a call prefix to a Result."""

    def __init__(self, volumes=None, build_status=0, inside_check=0, complete=False, verify_status=0,
                 seal_status=0):
        self.calls = []
        self.volumes = dict(volumes or {})
        self.build_status = build_status
        self.inside_check = inside_check
        self.complete = complete
        self.verify_status = verify_status
        self.seal_status = seal_status
        self.cleaned = []
        self.residuals = ()

    def run(self, *argv, check=True, timeout=45, data=None, binary=False):
        argv = tuple(map(str, argv))
        self.calls.append(argv)
        joined = " ".join(argv)
        if "type=bind" in joined or "/Volumes" in joined:
            raise AssertionError(f"bind mount or host path in {argv}")
        if argv[0] in ("run",) and "--pull" not in argv:
            raise AssertionError(f"run without --pull never: {argv}")
        if argv[:2] == ("container", "create") and "--pull=never" not in argv:
            raise AssertionError(f"create without --pull=never: {argv}")
        result = Result()
        if argv[:2] == ("volume", "inspect"):
            name = argv[2]
            result = (Result(0, json.dumps([{"Name": name, "Labels": self.volumes[name]}]))
                      if name in self.volumes else Result(1, "", f"get {name}: no such volume"))
        elif argv[:2] == ("volume", "create"):
            labels = dict(argv[i + 1].split("=", 1) for i, a in enumerate(argv) if a == "--label")
            self.volumes[argv[-1]] = labels
            result = Result(0, argv[-1] + "\n")
        elif argv[:2] == ("volume", "rm"):
            self.volumes.pop(argv[2], None)
        elif argv[:2] == ("container", "create"):
            result = Result(0, "c-build\n")
        elif argv[:2] == ("container", "start"):
            result = Result(self.build_status, "building\n", "")
        elif argv[:2] == ("container", "inspect"):
            result = Result(0, json.dumps([{"State": {"ExitCode": self.build_status}}]))
        elif argv[0] == "run" and "sha256sum" in argv:
            result = Result(self.inside_check, "postgresql-19.0.tar.bz2: OK\n")
        elif argv[0] == "run" and argv[-1].startswith("test -e"):
            result = Result(0 if self.complete else 1)
        elif argv[0] == "run" and argv[-2:-1] == ("-c",) and "framework-verified.tmp" in argv[-1]:
            result = Result(self.seal_status, "sealed " + "ee" * 32 + "\n" if not self.seal_status else "")
        elif argv[0] == "run" and argv[-2:-1] == ("-c",):
            result = Result(self.verify_status, "check build-complete present\n")
        elif argv[0] == "run" and "cat" in argv:
            result = Result(0, "1111  /opt/framework-pq/postgres/bin/postgres\n")
        if check and result.returncode:
            raise RuntimeError(f"docker {argv[0]} failed")
        return result

    def output(self, *argv, **kw):
        return self.run(*argv, **kw).stdout

    def inspect(self, kind, *names):
        return json.loads(self.output(kind, "inspect", *names))

    def image(self, image_id):
        self.calls.append(("image", image_id))

    def artifact(self, image_id, name, volume, manifest, sha256, sealed=False):
        self.calls.append(("artifact", name, volume, sha256) + (("sealed", manifest),) * bool(sealed))

    def cleanup(self, key, token):
        self.cleaned.append((key, token))
        return {"containers": [], "networks": [], "volumes": []}

    def kinds(self):
        return [call[:2] for call in self.calls]


def synthetic(directory, names=("a.tar.gz", "debian/b_1%3a2.0_arm64.deb")):
    directory.mkdir(parents=True, exist_ok=True)
    pins = []
    for index, name in enumerate(names):
        data = f"content {index}\n".encode()
        local = inputs.candidates(name)[-1]
        (directory / local).write_bytes(data)
        import hashlib
        pins.append((name, hashlib.sha256(data).hexdigest()))
    return tuple(pins)


def pins_agree():
    script = (ROOT / "test/pq_postgres/build_private_linux_native.sh").read_text()
    sums = re.search(r"<<'SUMS'\n(.*?)SUMS\n", script, re.DOTALL)[1]
    check(sums == inputs.manifest_text(inputs.PINS[:-1]),
          "the native pins are the build script's hash list, byte for byte")
    native = json.loads((ROOT / "config/native-dependencies.json").read_text())
    fixes = native["openssl_backports"]
    check(list(inputs.PINS[5:-1]) == [(p["commit"] + ".patch", p["sha256"]) for p in fixes["patches"]],
          "offline patch order and digests match provisioning")
    check(re.findall(r"^    ([a-f0-9]{40}\.patch)", script, re.M) ==
          [p["commit"] + ".patch" for p in fixes["patches"]], "installer applies only the pinned patches in order")
    check(inputs.manifest_text(fixes["outputs"].items()) in script, "patched output hashes agree")
    pins = dict(inputs.PINS)
    check(pins["openssl-3.5.10.tar.gz"] == native["openssl"]["sha256"]
          and pins["postgresql-15.20.tar.bz2"] == native["postgresql"]["sha256"],
          "OpenSSL and PostgreSQL 15.20 pins match config/native-dependencies.json")
    spec = (ROOT / "docs/superpowers/specs/2026-12-07-postgres-container-hosts-design.md").read_text()
    check(all(digest in spec for _, digest in inputs.PINS), "every pin appears in the spec's prerequisites")
    artifacts = json.loads((HERE / "artifacts.json").read_text())
    check(artifacts["schema_version"] == 1, "artifacts.json schema_version 1")
    check(artifacts["build_image"]["id"] == "sha256:53cc146418fe93a530d1e2dc2deac5ed5b075e3612d5e17ab3b5f6bfaade48fb"
          and artifacts["build_image"]["id"] in spec, "build image is the Amendment 1 buildpack-deps:trixie ID")
    record = artifacts["inputs"]
    check(record["files"] == pins and record["sha256"] == inputs.manifest_digest()
          and record["volume"] == inputs.volume_name() and record["manifest"] == inputs.MANIFEST,
          "artifacts.json inputs record matches the pins and manifest digest")
    native_record = artifacts.get("native")
    if native_record is not None:
        script_bytes = build_native.script_bytes()
        recipe = build_native.recipe_digest(artifacts["build_image"]["id"], record["sha256"], script_bytes)
        check(native_record["recipe"] == recipe and native_record["volume"] == build_native.volume_name(recipe)
              and native_record["container"] == build_native.container_arguments(),
              "artifacts.json native volume names the current image, inputs, build script and container arguments")
        manifest = "".join(f"{value}  {path}\n" for path, value in native_record["entries"].items())
        import hashlib
        check(hashlib.sha256(manifest.encode()).hexdigest() == native_record["native_manifest_sha256"]
              and native_record["native_manifest"] == build_native.MANIFEST,
              "artifacts.json native_manifest_sha256 is the sha256 of its recorded native-artifacts.sha256")
        check(native_record["sealed"] is True and native_record["manifest"] == engine_module.TREE_MANIFEST
              and native_record["marker"] == engine_module.VERIFIED_MARKER
              and re.fullmatch(r"[0-9a-f]{64}", native_record["sha256"]),
              "the native pin is the sealed whole-tree manifest, checked with its verified marker at use")


def verification(root):
    source = root / "src"
    pins = synthetic(source)
    found = inputs.verify(source, pins)
    check(sorted(found) == sorted(name for name, _ in pins), "verify maps every pin to a file")
    check(found["debian/b_1%3a2.0_arm64.deb"].name == "b_2.0_arm64.deb",
          "a Debian file saved without its epoch is accepted for the %3a name")
    data = (source / "a.tar.gz").read_bytes()
    (source / "a.tar.gz").write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    error = raises(lambda: inputs.verify(source, pins), inputs.InputError)
    check(error is not None and error.reason == "digest_mismatch:a.tar.gz", f"tampered archive refused ({error and error.reason})")
    (source / "a.tar.gz").write_bytes(data)
    (source / "b_2.0_arm64.deb").rename(root / "moved")
    error = raises(lambda: inputs.verify(source, pins), inputs.InputError)
    check(error is not None and error.reason == "missing:debian/b_1%3a2.0_arm64.deb",
          f"missing .deb refused ({error and error.reason})")
    (source / "b_2.0_arm64.deb").symlink_to(root / "moved")
    error = raises(lambda: inputs.verify(source, pins), inputs.InputError)
    check(error is not None and error.reason.startswith("not_regular:"), f"a linked input is refused ({error and error.reason})")
    (source / "b_2.0_arm64.deb").unlink()
    shutil.copy(root / "moved", source / "b_2.0_arm64.deb")
    shutil.copy(root / "moved", source / "b_1:2.0_arm64.deb")
    error = raises(lambda: inputs.verify(source, pins), inputs.InputError)
    check(error is not None and error.reason.startswith("ambiguous:"), f"two candidates for one pin are refused ({error and error.reason})")
    (source / "b_1:2.0_arm64.deb").unlink()
    error = raises(lambda: inputs.verify(source, (("x", "not-a-digest"),)), inputs.InputError)
    check(error is not None and error.reason == "bad_pin:x", "a malformed pin is refused")
    archive = tarfile.open(fileobj=io.BytesIO(inputs.tar_stream(inputs.verify(source, pins), pins)))
    members = {member.name: member for member in archive.getmembers()}
    check(set(members) == {"debian", "a.tar.gz", "debian/b_1%3a2.0_arm64.deb", inputs.MANIFEST},
          f"tar stream holds the pinned names and the manifest ({sorted(members)})")
    check(all(m.uid == 0 and m.gid == 0 and m.mtime == 0 and (m.isdir() or m.mode == 0o444) for m in members.values()),
          "tar entries are root-owned, read-only and dated 0")
    check(archive.extractfile(inputs.MANIFEST).read().decode() == inputs.manifest_text(pins),
          "the manifest in the volume is the sha256sum list of the pins")
    return source, pins


def population(source, pins):
    fake = FakeEngine()
    record = inputs.populate(fake, source, IMAGE, pins, out=io.StringIO())
    name = inputs.volume_name(pins)
    check(record["volume"] == name and name.startswith("fw-pq-inputs-") and record["sha256"] == inputs.manifest_digest(pins),
          "populate returns the volume named by the manifest digest")
    check(fake.volumes[name] == {inputs.ARTIFACT_KEY: "inputs", inputs.MANIFEST_KEY: inputs.manifest_digest(pins)},
          "the inputs volume carries the artifact and manifest labels")
    kinds = fake.kinds()
    check(kinds.index(("volume", "create")) < kinds.index(("container", "create")) < kinds.index(("cp", "-")),
          "volume created, then a never-started container, then docker cp")
    run = next(call for call in fake.calls if call[0] == "run")
    check({"--network", "none", "--read-only"} <= set(run) and "type=volume,src=" + name + ",dst=/inputs,readonly" in run
          and run[-2:] == ("-c", inputs.MANIFEST), "hashes are re-checked offline and read-only inside the engine")
    check(fake.cleaned and fake.cleaned[0][0] == engine_module.LABEL_KEY, "helper containers are cleaned by run label")
    # An existing volume is never reused or overwritten.
    fake = FakeEngine(volumes={name: {inputs.ARTIFACT_KEY: "inputs"}})
    error = raises(lambda: inputs.populate(fake, source, IMAGE, pins, out=io.StringIO()), inputs.InputError)
    check(error is not None and error.reason == "volume_exists" and ("volume", "create") not in fake.kinds(),
          "an existing inputs volume is refused before any change")
    # A tampered source never reaches the engine.
    data = (source / "a.tar.gz").read_bytes()
    (source / "a.tar.gz").write_bytes(b"x" + data)
    fake = FakeEngine()
    error = raises(lambda: inputs.populate(fake, source, IMAGE, pins, out=io.StringIO()), inputs.InputError)
    check(error is not None and error.reason == "digest_mismatch:a.tar.gz" and fake.calls == [],
          "a tampered archive is refused with no engine call")
    (source / "a.tar.gz").write_bytes(data)
    # A failed in-engine check removes the volume it created.
    fake = FakeEngine(inside_check=1)
    error = raises(lambda: inputs.populate(fake, source, IMAGE, pins, out=io.StringIO()), inputs.InputError)
    check(error is not None and error.reason == "volume_check_failed" and name not in fake.volumes,
          "a failed sha256sum -c inside the engine removes the inputs volume")
    fake = FakeEngine(volumes={"someone": {}})
    error = raises(lambda: inputs.remove_owned_volume(fake, "someone", "inputs"), inputs.InputError)
    check(error is not None and error.reason == "foreign_volume" and "someone" in fake.volumes,
          "a volume without this artifact label is never removed")


def building():
    artifacts = {"build_image": {"id": IMAGE},
                 "inputs": {"volume": "fw-pq-inputs-x", "manifest": inputs.MANIFEST, "sha256": "22" * 32}}
    script = b"#!/bin/sh\nexit 0\n"
    recipe = build_native.recipe_digest(IMAGE, "22" * 32, script)
    name = build_native.volume_name(recipe)
    check(name == "fw-pq-native-" + recipe[:16], "output volume named by the recipe digest")
    check(build_native.recipe_digest(IMAGE, "22" * 32, script + b"\n") != recipe
          and build_native.recipe_digest(IMAGE, "33" * 32, script) != recipe
          and build_native.recipe_digest("sha256:" + "cd" * 32, "22" * 32, script) != recipe,
          "the recipe changes with the build script, the inputs and the image")
    args = build_native.build_container_args(IMAGE, "fw-pq-inputs-x", name, "k", "t")
    joined = " ".join(args)
    for flag in ("--pull=never", "--network none", "--memory 3g", "--cpus 2", "--pids-limit 256",
                 "--security-opt no-new-privileges", "--tmpfs /build:rw,exec,size=1200m",
                 "--cap-drop ALL", "--env TAR_OPTIONS=--no-same-owner"):
        check(flag in joined, f"build container uses {flag}")
    # Fix round 1, M9: the native build ran with no capability at all.
    check(args.count("--cap-drop") == 1 and "--cap-add" not in args and "--privileged" not in args,
          "the build container adds no capability back")
    check(build_native.recipe_digest(IMAGE, "22" * 32, script) == recipe and engine_module.TREE_FORMAT == 2
          and '"tree_format"' in __import__("inspect").getsource(build_native.recipe_digest),
          "the recipe names the seal's tree format")
    check(build_native.recipe_digest(IMAGE, "22" * 32, script, container=[*build_native.LIMITS]) != recipe,
          "the recipe changes with the container arguments")
    check("type=volume,src=fw-pq-inputs-x,dst=/inputs,readonly" in args and "bind" not in joined
          and "/Volumes" not in joined, "inputs come read-only from the volume, never a bind mount")
    archive = tarfile.open(fileobj=io.BytesIO(build_native.script_tar(script)))
    member = archive.getmember(build_native.SCRIPT_PATH.strip("/"))
    check(member.mode == 0o555 and archive.extractfile(member).read() == script, "the build script arrives by docker cp")
    # Success records the manifest digest.
    fake = FakeEngine()
    record = build_native.build(fake, artifacts, script, io.StringIO(), out=io.StringIO())
    import hashlib
    check(record["volume"] == name and record["native_manifest_sha256"] == hashlib.sha256(
        b"1111  /opt/framework-pq/postgres/bin/postgres\n").hexdigest()
          and record["entries"] == {"/opt/framework-pq/postgres/bin/postgres": "1111"},
          "a successful build records native-artifacts.sha256 and its digest")
    check(record["sha256"] == "ee" * 32 and record["sealed"] is True and record["manifest"] == engine_module.TREE_MANIFEST,
          "a successful build pins the sealed tree manifest digest")
    runs = [call for call in fake.calls if call[0] == "run"]
    check(runs and all(call[call.index("--cap-drop") + 1] == "ALL" and "--read-only" in call and "none" in call
                       for call in runs if "--cap-drop" in call) and all("--cap-drop" in call for call in runs),
          "every helper container is offline, read-only and drops every capability")
    seal = [i for i, call in enumerate(fake.calls) if call[0] == "run" and "framework-verified.tmp" in call[-1]]
    verify = [i for i, call in enumerate(fake.calls) if call[0] == "run" and "check build-complete" in call[-1]]
    use = [i for i, call in enumerate(fake.calls) if call[:1] == ("artifact",) and call[-1:] == (("sealed", engine_module.TREE_MANIFEST),)]
    check(len(seal) == 1 and verify and use and verify[0] < seal[0] < use[0]
          and not any(",readonly" in part for part in fake.calls[seal[0]] if part.startswith("type=volume"))
          and all(",readonly" in part for part in fake.calls[verify[0]] if part.startswith("type=volume")),
          "the volume is sealed (writable) only after the read-only checks, then checked as every use does")
    # A failed read-only check never seals and removes the volume.
    failing = FakeEngine(verify_status=1)
    error = raises(lambda: build_native.build(failing, artifacts, script, io.StringIO(), out=io.StringIO()),
                   build_native.BuildError)
    check(error is not None and error.reason == "verify_failed" and name not in failing.volumes
          and not any(call[0] == "run" and "framework-verified.tmp" in call[-1] for call in failing.calls),
          "a failed check never writes the verified marker and removes the volume")
    failing = FakeEngine(seal_status=1)
    error = raises(lambda: build_native.build(failing, artifacts, script, io.StringIO(), out=io.StringIO()),
                   build_native.BuildError)
    check(error is not None and error.reason == "seal_failed" and name not in failing.volumes,
          "a failed seal removes the volume")
    check(("artifact", "inputs", "fw-pq-inputs-x", "22" * 32) in fake.calls,
          "the inputs volume manifest is checked against its pin before building")
    check(fake.volumes[name] == {inputs.ARTIFACT_KEY: "native", inputs.MANIFEST_KEY: recipe},
          "the native volume carries the artifact and recipe labels")
    # A non-empty (here: any existing) output volume is refused before a container is created.
    fake = FakeEngine(volumes={name: {inputs.ARTIFACT_KEY: "native"}})
    error = raises(lambda: build_native.build(fake, artifacts, script, io.StringIO(), out=io.StringIO()),
                   build_native.BuildError)
    check(error is not None and error.reason == "output_volume_exists"
          and ("container", "create") not in fake.kinds(), "an existing output volume is refused")
    # A failed build leaves no complete volume behind.
    fake = FakeEngine(build_status=1)
    out = io.StringIO()
    error = raises(lambda: build_native.build(fake, artifacts, script, io.StringIO(), out=out), build_native.BuildError)
    check(error is not None and error.reason == "build_failed" and name not in fake.volumes
          and "has no build-complete marker" in out.getvalue(),
          "a failed build reports no build-complete marker and removes its output volume")
    check(("container", "rm") in fake.kinds() and fake.cleaned, "the build container is removed and the run label cleaned")


FAKE_OPENSSL = """#!/bin/sh
here=$(dirname "$0")
case "$*" in
  *"-provider legacy"*) test -e "$here/../legacy-loads" && exit 0; exit 1 ;;
  "list -providers") test -e "$here/../default-fails" && exit 1; exit 0 ;;
  version) echo "OpenSSL 3.5.10+ds.1 (fake)" ;;
esac
"""
FAKE_LDD = """#!/bin/sh
cat "$FAKE_LDD_OUTPUT"
"""


def native_tree(root):
    """A fabricated /opt/framework-pq that passes VERIFY, with a fake ldd. Returns (stage, env)."""
    stage = root / "opt" / "framework-pq"
    shutil.rmtree(root, ignore_errors=True)
    stage.mkdir(parents=True)
    tools = root / "tools"
    tools.mkdir()
    (tools / "ldd").write_text(FAKE_LDD)
    (tools / "ldd").chmod(0o755)
    files = {"postgres/bin/postgres": "#!/bin/sh\necho 'postgres (PostgreSQL) 19.0'\n",
             "postgres/bin/psql": "psql\n",
             "postgres/bin/pg_config": "#!/bin/sh\necho \"'--with-ssl=openssl'\"\n"}
    for prefix, defines in (("openssl-server", ["ENGINE"]), ("openssl-client", ["DEPRECATED", "ENGINE"])):
        files[f"{prefix}/lib/libssl.so.3"] = f"{prefix} ssl\n"
        files[f"{prefix}/lib/libcrypto.so.3"] = f"{prefix} crypto\n"
        files[f"{prefix}/bin/openssl"] = FAKE_OPENSSL
        files[f"{prefix}/include/openssl/configuration.h"] = (
            "".join(f"# define OPENSSL_NO_{name}\n" for name in defines) + "# define OPENSSL_NO_TESTS\n")
        for empty in ("engines-3", "ossl-modules"):
            (stage / prefix / "lib" / empty).mkdir(parents=True)
    for name, text in files.items():
        path = stage / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        if text.startswith("#!"):
            path.chmod(0o755)
    ssl = stage / "openssl-server" / "lib"
    linkage = (f"\tlibssl.so.3 => {ssl}/libssl.so.3 (0x0000ffff00000000)\n"
               f"\tlibcrypto.so.3 => {ssl}/libcrypto.so.3 (0x0000ffff00000000)\n")
    (stage / "postgres-linkage.txt").write_text(linkage)
    (root / "ldd-output").write_text(linkage)
    import hashlib
    listed = ["postgres/bin/postgres", "postgres/bin/psql", "openssl-server/lib/libssl.so.3",
              "openssl-server/lib/libcrypto.so.3", "openssl-client/lib/libssl.so.3", "openssl-client/lib/libcrypto.so.3"]
    (stage / "native-artifacts.sha256").write_text("".join(
        f"{hashlib.sha256((stage / name).read_bytes()).hexdigest()}  {stage / name}\n" for name in listed))
    (stage / "build-complete").write_text("")
    env = {"PATH": f"{tools}:/usr/bin:/bin:/usr/sbin:/sbin", "FAKE_LDD_OUTPUT": str(root / "ldd-output"),
           "LC_ALL": "C", "HOME": str(root)}
    return stage, env


def run_sh(script, env):
    return subprocess.run(["/bin/sh", "-c", script], capture_output=True, text=True, env=env, timeout=120)


def verify_offline(root):
    """Task 3 review, Minor 3: VERIFY itself, run with /bin/sh on a fabricated tree."""
    base = root / "verify"
    stage, env = native_tree(base)
    good = run_sh(build_native.verify_script(str(stage)), env)
    check(good.returncode == 0 and good.stdout.count("\ncheck ") + good.stdout.startswith("check ") == 6
          and "check all native checks passed" in good.stdout,
          f"VERIFY passes a well-formed tree ({good.returncode}: {good.stderr.strip()[-200:]})")
    ssl = stage / "openssl-server" / "lib"

    def edit(path, old, new):
        path.write_text(path.read_text().replace(old, new))

    def config(prefix):
        return stage / prefix / "include" / "openssl" / "configuration.h"

    cases = [
        ("no build-complete marker", lambda: (stage / "build-complete").unlink(), "no build-complete marker"),
        ("tampered artifact", lambda: (stage / "postgres/bin/psql").write_text("other\n"),
         "native-artifacts.sha256 does not match"),
        ("linkage text without libssl", lambda: edit(stage / "postgres-linkage.txt", f"{ssl}/libssl", "/usr/lib/libssl"),
         "linkage libssl"),
        ("linkage text without libcrypto",
         lambda: edit(stage / "postgres-linkage.txt", f"{ssl}/libcrypto", "/usr/lib/libcrypto"), "linkage libcrypto"),
        ("ldd resolves the system libssl", lambda: edit(base / "ldd-output", f"{ssl}/libssl", "/usr/lib/libssl"),
         "ldd libssl"),
        ("ldd resolves the system libcrypto",
         lambda: edit(base / "ldd-output", f"{ssl}/libcrypto", "/usr/lib/libcrypto"), "ldd libcrypto"),
        ("client keeps the deprecated API", lambda: edit(config("openssl-client"), "# define OPENSSL_NO_DEPRECATED\n", ""),
         "openssl-client keeps DEPRECATED"),
        ("client keeps engines", lambda: edit(config("openssl-client"), "# define OPENSSL_NO_ENGINE\n", ""),
         "openssl-client keeps ENGINE"),
        ("server keeps engines", lambda: edit(config("openssl-server"), "# define OPENSSL_NO_ENGINE\n", ""),
         "openssl-server keeps ENGINE"),
        ("server lacks the deprecated API",
         lambda: edit(config("openssl-server"), "# define OPENSSL_NO_TESTS", "# define OPENSSL_NO_DEPRECATED"),
         "openssl-server lacks the deprecated API"),
        ("server installs an engine", lambda: (ssl / "engines-3" / "padlock.so").write_text("x"),
         "openssl-server installs engines"),
        ("client installs a provider module",
         lambda: (stage / "openssl-client/lib/ossl-modules/legacy.so").write_text("x"),
         "openssl-client installs provider modules"),
        ("server default provider fails", lambda: (stage / "openssl-server/default-fails").write_text(""),
         "openssl-server default provider"),
        ("client loads the legacy provider", lambda: (stage / "openssl-client/legacy-loads").write_text(""),
         "openssl-client loads the legacy provider"),
        ("server loads the legacy provider", lambda: (stage / "openssl-server/legacy-loads").write_text(""),
         "openssl-server loads the legacy provider"),
    ]
    for description, change, message in cases:
        stage, env = native_tree(base)
        ssl = stage / "openssl-server" / "lib"
        change()
        result = run_sh(build_native.verify_script(str(stage)), env)
        check(result.returncode != 0 and message in result.stderr
              and "check all native checks passed" not in result.stdout,
              f"VERIFY refuses: {description} ({result.returncode}, {result.stderr.strip()[-120:]!r})")


def seal_offline(root):
    """Task 3 review, Minors 5 and 6: the whole-tree seal and the check every use runs."""
    base = root / "seal"
    stage, env = native_tree(base)
    (stage / "openssl-server/lib/libssl.so").symlink_to("libssl.so.3")
    check_script = engine_module.sealed_check_script(str(stage))
    unsealed = run_sh(check_script, env)
    check(unsealed.returncode != 0 and "no framework-verified marker" in unsealed.stderr,
          "a volume with build-complete but no verified marker (orphaned build) is refused at use")
    # The temporary file inherits the caller's umask. Check the pre-seal mode.
    marker = (stage / "build-complete").stat()
    marker_mode = format(marker.st_mode & 0o7777, "o")
    sealed = run_sh(engine_module.seal_script(str(stage)), env)
    words = sealed.stdout.split()
    import hashlib
    check(sealed.returncode == 0 and words[:1] == ["sealed"]
          and words[1] == hashlib.sha256((stage / engine_module.TREE_MANIFEST).read_bytes()).hexdigest(),
          f"seal writes the tree manifest and prints its digest ({sealed.stderr.strip()})")
    listing = (stage / engine_module.TREE_MANIFEST).read_text()
    uid, gid = os.getuid(), marker.st_gid
    mode = oct(os.stat(stage / "openssl-server/lib/engines-3").st_mode & 0o7777)[2:]
    check("file " in listing and re.search(r"^link \d+ \d+ \d+ ./openssl-server/lib/libssl.so -> libssl.so.3$",
                                           listing, re.MULTILINE)
          and re.search(rf"^dir 0?{mode} {uid} {gid} ./openssl-server/lib/engines-3$", listing, re.MULTILINE)
          and re.search(rf"^file [0-9a-f]{{64}} 0?{marker_mode} {uid} {gid} \./build-complete$", listing, re.MULTILINE)
          and engine_module.VERIFIED_MARKER not in listing,
          "the tree manifest lists every file, link and directory with its mode, owner and group, "
          "but not the seal files")
    check((stage / engine_module.VERIFIED_MARKER).read_text() == f"verified {words[1]}\n",
          "the verified marker names the tree manifest digest")
    ok = run_sh(check_script, env)
    check(ok.returncode == 0 and ok.stdout.split()[-1:] == [words[1]], "an unchanged sealed tree passes at use")
    again = run_sh(engine_module.seal_script(str(stage)), env)
    check(again.returncode != 0 and "already sealed" in again.stderr, "a sealed volume is never re-sealed")
    fresh, fresh_env = native_tree(root / "seal-tmp")
    (fresh / "framework-verified.tmp").write_text("x")
    refused = run_sh(engine_module.seal_script(str(fresh)), fresh_env)
    check(refused.returncode != 0 and "leftover seal temporary framework-verified.tmp" in refused.stderr
          and not (fresh / engine_module.TREE_MANIFEST).exists(),
          "the seal refuses a volume that already holds a seal temporary")
    kept = (stage / engine_module.TREE_MANIFEST).read_bytes()
    (stage / engine_module.TREE_MANIFEST).unlink()
    again = run_sh(engine_module.seal_script(str(stage)), env)
    check(again.returncode != 0 and "already sealed" in again.stderr
          and not (stage / engine_module.TREE_MANIFEST).exists(),
          "a marker alone also stops a re-seal")
    (stage / engine_module.TREE_MANIFEST).write_bytes(kept)
    snapshot = {path: (path.read_bytes(), os.stat(path).st_mode & 0o7777, os.stat(path).st_gid)
                for path in stage.rglob("*") if path.is_file() and not path.is_symlink()}
    modes = {path: os.stat(path).st_mode & 0o7777 for path in stage.rglob("*") if path.is_dir()}

    def restore():
        for path in list(stage.rglob("*")):
            if (path.is_file() or path.is_symlink()) and path not in snapshot:
                path.unlink()
        for path, mode in modes.items():
            path.chmod(mode)
        for path, (data, mode, gid) in snapshot.items():
            if path.exists():
                path.chmod(0o644)
            path.write_bytes(data)
            path.chmod(mode)
            if os.stat(path).st_gid != gid:
                os.chown(path, -1, gid)
        link = stage / "openssl-server/lib/libssl.so"
        if link.is_symlink():
            link.unlink()
        link.symlink_to("libssl.so.3")

    def overwrite(path, text):
        path.chmod(0o644)
        path.write_text(text)

    cases = [
        ("a changed file", lambda: (stage / "postgres/bin/psql").write_text("other\n"), "differs"),
        ("a file outside the old manifest", lambda: (stage / "postgres/bin/extra").write_text("x"), "differs"),
        ("a removed file", lambda: (stage / "postgres-linkage.txt").unlink(), "differs"),
        ("a retargeted link", lambda: ((stage / "openssl-server/lib/libssl.so").unlink(),
                                       (stage / "openssl-server/lib/libssl.so").symlink_to("/usr/lib/libssl.so.3")),
         "differs"),
        ("a missing marker", lambda: (stage / engine_module.VERIFIED_MARKER).unlink(), "no framework-verified marker"),
        ("a marker naming another manifest",
         lambda: overwrite(stage / engine_module.VERIFIED_MARKER, "verified " + "0" * 64 + "\n"), "does not name"),
        ("a rewritten manifest", lambda: overwrite(stage / engine_module.TREE_MANIFEST, listing + "dir ./x\n"),
         "does not name"),
        # Fix round 1, M7: modes and owners are part of the tree, and seal temporaries must be absent.
        ("a file made executable", lambda: (stage / "postgres-linkage.txt").chmod(0o755), "differs"),
        ("a file made group-writable", lambda: (stage / "postgres/bin/psql").chmod(0o664), "differs"),
        ("a directory made world-writable", lambda: (stage / "openssl-server/lib/engines-3").chmod(0o777), "differs"),
        ("a leftover tree temporary", lambda: (stage / "framework-tree.sha256.tmp").write_text("x"),
         "leftover seal temporary framework-tree.sha256.tmp"),
        ("a leftover marker temporary", lambda: (stage / "framework-verified.tmp").write_text("x"),
         "leftover seal temporary framework-verified.tmp"),
        ("a leftover temporary that is a link", lambda: (stage / "framework-verified.tmp").symlink_to("/nonexistent"),
         "leftover seal temporary framework-verified.tmp"),
    ]
    other_groups = [g for g in os.getgroups() if g != os.stat(stage / "build-complete").st_gid]
    if other_groups:
        cases.append(("a file given another group",
                      lambda: os.chown(stage / "postgres/bin/psql", -1, other_groups[0]), "differs"))
    for description, change, message in cases:
        restore()
        check(run_sh(check_script, env).returncode == 0, f"restored before: {description}")
        change()
        result = run_sh(check_script, env)
        check(result.returncode != 0 and message in result.stderr,
              f"the use-site check refuses {description} ({result.returncode}, {result.stderr.strip()!r})")


def opam_listing(root):
    cache = root / "cache"
    import hashlib
    good = b"good archive"
    stale = b"stale archive"
    for algorithm, data in (("sha256", good), ("sha512", b"other bytes")):
        value = hashlib.new(algorithm, data).hexdigest()
        path = cache / algorithm / value[:2] / value
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    wrong = hashlib.sha256(stale).hexdigest()
    (cache / "sha256" / wrong[:2]).mkdir(parents=True, exist_ok=True)
    (cache / "sha256" / wrong[:2] / wrong).write_bytes(b"not the stale archive")
    export = root / "deps.export"
    export.write_text(f'''opam-version: "2.0"
installed: [
  "a.1"
  "b.2"
  "base-unix.base"
  "c.3"
]
package "a" {{
  version: "1"
  url {{
    src: "https://example.invalid/a-1.tbz"
    checksum: [
      "md5=00000000000000000000000000000000"
      "sha256={hashlib.sha256(good).hexdigest()}"
    ]
  }}
}}
package "b" {{
  version: "2"
  url {{
    src:
      "https://example.invalid/b-2.tbz"
    checksum:
      "sha256={wrong}"
  }}
}}
package "c" {{
  version: "3"
  url {{
    src: "https://example.invalid/c-3.tbz"
    checksum: "sha512={'ab' * 64}"
  }}
  extra-source "x.patch" {{
    src: "https://example.invalid/x.patch"
    checksum: "sha512={hashlib.sha512(b'other bytes').hexdigest()}"
  }}
}}
''')
    missing, summary = inputs.missing_opam(export, cache)
    names = [(item["package"], item["kind"]) for item in missing]
    check(names == [("b.2", "url"), ("c.3", "url")],
          f"missing-opam lists absent and content-mismatched archives only ({names})")
    check(missing[0]["src"] == "https://example.invalid/b-2.tbz" and missing[0]["checksums"] == [f"sha256={wrong}"],
          "missing-opam keeps the recorded source and checksums")
    check(summary["installed"] == 4 and summary["without_source"] == ["base-unix.base"] and summary["sources"] == 4
          and summary["cached"] == 2, f"missing-opam summary counts ({summary})")
    listing = subprocess.run([sys.executable, "-B", "-I", str(HERE / "inputs.py"), "missing-opam",
                              "--export", str(export), "--cache", str(cache), "--json"],
                             capture_output=True, text=True, timeout=60)
    parsed = json.loads(listing.stdout)
    check(listing.returncode == 0 and parsed["schema_version"] == 1 and len(parsed["missing"]) == 2,
          "missing-opam --json runs offline as a command")


def main():
    root = Path(tempfile.mkdtemp(prefix="fwpn-"))
    try:
        pins_agree()
        source, pins = verification(root)
        population(source, pins)
        building()
        verify_offline(root)
        seal_offline(root)
        opam_listing(root)
    except Exception as error:  # a crash is a failure, not a pass
        import traceback
        traceback.print_exc()
        check(False, f"raised {type(error).__name__}: {error}")
    finally:
        shutil.rmtree(root, ignore_errors=True)
    if FAILURES:
        print(f"{len(FAILURES)} failed")
        sys.exit(1)
    print("all native input checks passed")


if __name__ == "__main__":
    main()
