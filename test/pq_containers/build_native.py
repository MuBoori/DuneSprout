"""Build PostgreSQL 19.0 and the two OpenSSL 3.5.10+ds.1 prefixes offline in an engine volume.

Explicitly invoked, never part of an alias. It runs the reviewed
`test/pq_postgres/build_private_linux_native.sh` in a disposable container with
`--network none`, `--pull=never`, `--memory 3g`, `--cpus 2`, a PID limit and
`no-new-privileges`, every capability dropped with none added back, and
`TAR_OPTIONS=--no-same-owner` so that unpacking never needs CHOWN (fix round 1,
M9). Its inputs come from the read-only `fw-pq-inputs-<digest>` volume (see
inputs.py), never from a bind mount; the script itself arrives by `docker cp`.
The output is a new `fw-pq-native-<digest>` volume, where the digest names the
recipe (image ID, inputs manifest, build script, container arguments and the
seal's tree format). An existing output volume is refused. A failed build removes the
output volume after showing that it holds no `build-complete` marker. After the
read-only checks pass, a capability-free container seals the volume: it writes
`framework-tree.sha256` (every file's SHA-256, every link and directory, each
with its mode, owner and group) and then
the `framework-verified` marker. Every use re-checks both (engine.artifact with
`sealed=True`), so an orphaned build container that finishes after its driver
was killed never yields a usable volume.

Usage:
  python3 -B -I build_native.py build [--log PATH] [--record]
  python3 -B -I build_native.py negatives SOURCE_DIR
"""
import argparse
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import engine as engine_module  # noqa: E402
import inputs as inputs_module  # noqa: E402

SCRIPT = HERE.parent / "pq_postgres" / "build_private_linux_native.sh"
ARTIFACTS = HERE / "artifacts.json"
VOLUME_PREFIX = "fw-pq-native-"
MANIFEST = "native-artifacts.sha256"
STAGE = "/opt/framework-pq"
SCRIPT_PATH = "/framework-build/build.sh"
# Spec "CI and host constraints": 3 GiB, 2 CPUs, a 1,200 MiB executable build tmpfs.
LIMITS = ("--network", "none", "--memory", "3g", "--memory-swap", "3g", "--cpus", "2",
          "--pids-limit", "256", "--security-opt", "no-new-privileges", "--restart", "no",
          "--tmpfs", "/build:rw,exec,size=1200m")
# Fix round 1, M9 (after Task 3 review, Minor 4): no capability at all. tar keeps
# the extracting user as owner (TAR_OPTIONS), and dpkg -i and `make install` run
# as root on root-owned paths, which needs neither CHOWN nor DAC_OVERRIDE.
BUILD_CAPABILITIES = ("--cap-drop", "ALL", "--env", "TAR_OPTIONS=--no-same-owner")
HELPER = ("--network", "none", "--read-only", *engine_module.HELPER_SECURITY)
BUILD_TIMEOUT = 2 * 60 * 60
# Read-only checks of a finished output volume. Prints one `check ...` line per fact.
# `verify_script(stage)` prefixes STAGE; the offline test runs it on a fabricated tree.
VERIFY = r"""set -eu
fail() { echo "$*" >&2; exit 1; }
cd "$STAGE"
test -f build-complete || fail "no build-complete marker"
echo "check build-complete present"
sha256sum -c native-artifacts.sha256 || fail "native-artifacts.sha256 does not match"
ssl="$STAGE/openssl-server/lib"
grep -F "libssl.so.3 => $ssl/libssl.so.3" postgres-linkage.txt || fail "linkage libssl"
grep -F "libcrypto.so.3 => $ssl/libcrypto.so.3" postgres-linkage.txt || fail "linkage libcrypto"
ldd postgres/bin/postgres | grep -F "libssl.so.3 => $ssl/libssl.so.3" >/dev/null || fail "ldd libssl"
ldd postgres/bin/postgres | grep -F "libcrypto.so.3 => $ssl/libcrypto.so.3" >/dev/null || fail "ldd libcrypto"
echo "check ldd resolves libssl and libcrypto under openssl-server/lib"
defined() { grep -Eq "^# *define OPENSSL_NO_$2\$" "$1/include/openssl/configuration.h"; }
for feature in DEPRECATED ENGINE; do
  defined openssl-client "$feature" || fail "openssl-client keeps $feature"
done
defined openssl-server ENGINE || fail "openssl-server keeps ENGINE"
if defined openssl-server DEPRECATED; then fail "openssl-server lacks the deprecated API"; fi
echo "check openssl-client defines OPENSSL_NO_DEPRECATED and OPENSSL_NO_ENGINE"
echo "check openssl-server defines OPENSSL_NO_ENGINE and keeps the deprecated API"
# no-legacy has no configuration.h macro; it shows as a missing legacy provider.
for prefix in openssl-client openssl-server; do
  test -z "$(ls -A "$prefix/lib/engines-3" 2>/dev/null)" || fail "$prefix installs engines"
  test -z "$(ls -A "$prefix/lib/ossl-modules" 2>/dev/null)" || fail "$prefix installs provider modules"
  LD_LIBRARY_PATH="$prefix/lib" "$prefix/bin/openssl" version | grep -Fq 'OpenSSL 3.5.10+ds.1 ' || fail "$prefix missing backports"
  LD_LIBRARY_PATH="$prefix/lib" "$prefix/bin/openssl" list -providers >/dev/null || fail "$prefix default provider"
  if LD_LIBRARY_PATH="$prefix/lib" "$prefix/bin/openssl" list -providers -provider legacy >/dev/null 2>&1; then
    fail "$prefix loads the legacy provider"
  fi
done
echo "check both prefixes install no engines or provider modules and cannot load the legacy provider"
LD_LIBRARY_PATH=openssl-client/lib openssl-client/bin/openssl version
postgres/bin/postgres --version
postgres/bin/pg_config --configure
sha256sum native-artifacts.sha256
echo "check all native checks passed"
"""


def verify_script(stage=STAGE):
    return engine_module.stage_prefix(stage) + VERIFY


class BuildError(Exception):
    def __init__(self, reason, detail=""):
        super().__init__(reason)
        self.reason = reason
        self.detail = detail


def load_artifacts(path=ARTIFACTS):
    return json.loads(Path(path).read_text())


def script_bytes(path=SCRIPT):
    return Path(path).read_bytes()


def container_arguments():
    """The build container's resource and security arguments, part of the recipe."""
    return [*LIMITS, *BUILD_CAPABILITIES]


def recipe_digest(image_id, inputs_sha256, script, container=None):
    """The output volume's identity: image ID, inputs manifest, build script and container arguments."""
    record = json.dumps({"image": image_id, "inputs": inputs_sha256, "tree_format": engine_module.TREE_FORMAT,
                         "build_script": hashlib.sha256(script).hexdigest(),
                         "container": container_arguments() if container is None else list(container)},
                        sort_keys=True)
    return hashlib.sha256(record.encode()).hexdigest()


def volume_name(recipe):
    return VOLUME_PREFIX + recipe[:16]


def script_tar(script):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
        directory = tarfile.TarInfo(SCRIPT_PATH.strip("/").split("/")[0])
        directory.type, directory.mode = tarfile.DIRTYPE, 0o755
        archive.addfile(directory)
        info = tarfile.TarInfo(SCRIPT_PATH.strip("/"))
        info.size, info.mode = len(script), 0o555
        archive.addfile(info, io.BytesIO(script))
    return buffer.getvalue()


def build_container_args(image_id, inputs_volume, output_volume, key, token):
    """`docker container create` arguments for the offline build. No bind mounts."""
    return ("container", "create", "--pull=never", *container_arguments(),
            "--label", f"{key}={token}",
            "--mount", f"type=volume,src={inputs_volume},dst=/inputs,readonly",
            "--mount", f"type=volume,src={output_volume},dst={STAGE}",
            "--entrypoint", "/bin/sh", image_id, SCRIPT_PATH)


def output_complete(engine, image_id, volume, key, token):
    """True when the output volume holds a build-complete marker (checked read-only, offline)."""
    probe = engine.run("run", "--rm", "--pull", "never", *HELPER,
                       "--label", f"{key}={token}",
                       "--mount", f"type=volume,src={volume},dst={STAGE},readonly",
                       "--entrypoint", "/bin/sh", image_id, "-c", f"test -e {STAGE}/build-complete",
                       check=False, timeout=120)
    return probe.returncode == 0


def run_build(engine, image_id, inputs_volume, output_volume, script, log, key, token):
    """Run the build script once. Returns the container's exit status; output goes to `log`."""
    created = engine.output(*build_container_args(image_id, inputs_volume, output_volume, key, token)).strip()
    try:
        engine.run("cp", "-", f"{created}:/", data=script_tar(script), binary=True, timeout=120)
        started = engine.run("container", "start", "--attach", created, check=False, timeout=BUILD_TIMEOUT)
        log.write(started.stdout)
        log.write(started.stderr)
        log.flush()
        state = engine.inspect("container", created)[0]["State"]
        return int(state.get("ExitCode", started.returncode))
    finally:
        engine.run("container", "rm", "--force", created, check=False, timeout=90)


def verify_output(engine, image_id, volume, key, token):
    """Run VERIFY read-only against the output volume. Returns (manifest sha256, manifest text, output)."""
    result = engine.run("run", "--rm", "--pull", "never", *HELPER,
                        "--label", f"{key}={token}",
                        "--mount", f"type=volume,src={volume},dst={STAGE},readonly",
                        "--entrypoint", "/bin/sh", image_id, "-c", verify_script(), check=False, timeout=300)
    if result.returncode:
        raise BuildError("verify_failed", (result.stdout + result.stderr)[-2000:])
    manifest = engine.run("run", "--rm", "--pull", "never", *HELPER,
                          "--label", f"{key}={token}",
                          "--mount", f"type=volume,src={volume},dst={STAGE},readonly",
                          "--entrypoint", "cat", image_id, f"{STAGE}/{MANIFEST}", timeout=60).stdout
    return hashlib.sha256(manifest.encode()).hexdigest(), manifest, result.stdout


def seal_output(engine, image_id, volume, key, token):
    """Write the tree manifest and the verified marker. Called only after verify_output passed."""
    result = engine.run("run", "--rm", "--pull", "never", *HELPER,
                        "--label", f"{key}={token}",
                        "--mount", f"type=volume,src={volume},dst={STAGE}",
                        "--entrypoint", "/bin/sh", image_id, "-c", engine_module.seal_script(STAGE),
                        check=False, timeout=600)
    words = result.stdout.split()
    if result.returncode or len(words) != 2 or words[0] != "sealed":
        raise BuildError("seal_failed", (result.stdout + result.stderr)[-2000:])
    return words[1]


def create_output_volume(engine, name, recipe):
    if inputs_module.volume_exists(engine, name):
        raise BuildError("output_volume_exists", f"{name} already exists; remove it by label to rebuild")
    engine.run("volume", "create", "--label", f"{inputs_module.ARTIFACT_KEY}=native",
               "--label", f"{inputs_module.MANIFEST_KEY}={recipe}", name)


def build(engine, artifacts, script, log, out=sys.stdout):
    """Build into a new output volume and return the native record for artifacts.json."""
    image_id = artifacts["build_image"]["id"]
    engine.image(image_id)
    pinned = artifacts["inputs"]
    engine.artifact(image_id, "inputs", pinned["volume"], pinned["manifest"], pinned["sha256"])
    recipe = recipe_digest(image_id, pinned["sha256"], script)
    name = volume_name(recipe)
    create_output_volume(engine, name, recipe)
    key, token = engine_module.new_label()
    try:
        status = run_build(engine, image_id, pinned["volume"], name, script, log, key, token)
        if status:
            complete = output_complete(engine, image_id, name, key, token)
            print(f"build exited {status}; output volume {name} "
                  f"{'HAS' if complete else 'has no'} build-complete marker", file=out)
            raise BuildError("build_failed", f"exit {status}")
        digest, manifest, checks = verify_output(engine, image_id, name, key, token)
        print(checks.rstrip(), file=out)
        tree = seal_output(engine, image_id, name, key, token)
        # The same check every later use runs: marker present, tree unchanged.
        engine.artifact(image_id, "native", name, engine_module.TREE_MANIFEST, tree, sealed=True)
        print(f"check sealed {engine_module.TREE_MANIFEST} {tree} and {engine_module.VERIFIED_MARKER}", file=out)
    except BaseException:
        inputs_module.remove_owned_volume(engine, name, "native")
        raise
    finally:
        engine.cleanup(key, token)
    entries = {}
    for line in manifest.splitlines():
        value, path = line.split(None, 1)
        entries[path.strip()] = value
    return {"volume": name, "manifest": engine_module.TREE_MANIFEST, "sha256": tree, "sealed": True,
            "marker": engine_module.VERIFIED_MARKER, "recipe": recipe,
            "build_script_sha256": hashlib.sha256(script).hexdigest(),
            "container": container_arguments(),
            "native_manifest": MANIFEST, "native_manifest_sha256": digest, "entries": entries}


def negatives(engine, artifacts, source_dir, script, out=sys.stdout):
    """Live refusals with throwaway labelled volumes: tampered archive, missing .deb, non-empty output.

    Returns [(case, passed, detail)]. Every volume and container carries this run's
    random label and is removed by it.
    """
    image_id = artifacts["build_image"]["id"]
    engine.image(image_id)
    files = inputs_module.verify(source_dir)
    key, token = engine_module.new_label()
    results = []

    def volume(suffix):
        name = f"fw-pq-negative-{token[:12]}-{suffix}"
        engine.run("volume", "create", "--label", f"{key}={token}", name)
        return name

    def inputs_volume(suffix, pins, contents):
        name = volume(suffix)
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
            folder = tarfile.TarInfo("debian")
            folder.type, folder.mode = tarfile.DIRTYPE, 0o755
            archive.addfile(folder)
            for pin, _ in pins:
                data = contents[pin]
                info = tarfile.TarInfo(pin)
                info.size, info.mode = len(data), 0o444
                archive.addfile(info, io.BytesIO(data))
        inputs_module.copy_into_volume(engine, image_id, name, "/inputs", buffer.getvalue(), key, token)
        return name

    def attempt(case, inputs_name, output_name, expect=None, absent=None):
        log = io.StringIO()
        status = run_build(engine, image_id, inputs_name, output_name, script, log, key, token)
        complete = output_complete(engine, image_id, output_name, key, token)
        text = log.getvalue()
        saw = expect is None or expect in text
        clean = absent is None or absent not in text
        passed = status != 0 and not complete and saw and clean
        detail = (f"exit {status}, build-complete {'present' if complete else 'absent'}"
                  + (f", saw {expect!r}: {saw}" if expect else "")
                  + (f", never reached {absent!r}: {clean}" if absent else ""))
        tail = [line for line in text.splitlines() if "FAILED" in line or "WARNING" in line or "No such" in line]
        results.append((case, passed, detail, tail[-4:]))
        print(f"{'PASS' if passed else 'FAIL'} negative {case}: {detail}", file=out)
        for line in tail[-4:]:
            print(f"  {line}", file=out)

    real = {pin: files[pin].read_bytes() for pin, _ in inputs_module.PINS}
    try:
        tampered = dict(real)
        data = bytearray(tampered["postgresql-19.0.tar.bz2"])
        data[len(data) // 2] ^= 0x01
        tampered["postgresql-19.0.tar.bz2"] = bytes(data)
        attempt("tampered-archive", inputs_volume("tampered", inputs_module.PINS, tampered), volume("out1"),
                "postgresql-19.0.tar.bz2: FAILED")
        without = [pin for pin in inputs_module.PINS if pin[0] != "debian/m4_1.4.19-8_arm64.deb"]
        attempt("missing-deb", inputs_volume("missing", without, real), volume("out2"),
                "debian/m4_1.4.19-8_arm64.deb: FAILED open or read")
        good = inputs_volume("good", inputs_module.PINS, real)
        occupied = volume("out3")
        marker = io.BytesIO()
        with tarfile.open(fileobj=marker, mode="w") as archive:
            info = tarfile.TarInfo("stale-file")
            info.size = 6
            archive.addfile(info, io.BytesIO(b"stale\n"))
        inputs_module.copy_into_volume(engine, image_id, occupied, STAGE, marker.getvalue(), key, token)
        # The script's own guard stops before hashing; build() refuses earlier still.
        attempt("non-empty-output", good, occupied, absent="postgresql-19.0.tar.bz2: OK")
        try:
            create_output_volume(engine, occupied, "0" * 64)
            refused = False
        except BuildError as error:
            refused = error.reason == "output_volume_exists"
        results.append(("existing-output-volume", refused, "build_native refuses an existing output volume", []))
        print(f"{'PASS' if refused else 'FAIL'} negative existing-output-volume: refused before any container",
              file=out)
    finally:
        removed = engine.cleanup(key, token)
        print(f"cleanup removed {len(removed['containers'])} containers, {len(removed['networks'])} networks "
              f"and {len(removed['volumes'])} volumes by label", file=out)
    return results


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--context")
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("build")
    run.add_argument("--log", type=Path, required=True)
    run.add_argument("--record", action="store_true", help="write the native record into artifacts.json")
    negative = commands.add_parser("negatives")
    negative.add_argument("source", type=Path)
    args = parser.parse_args(argv)
    artifacts = load_artifacts()
    script = script_bytes()
    try:
        engine = engine_module.connect(args.context)
        suffix = "".join(f" residual={item}" for item in engine.residuals)
        if args.command == "negatives":
            results = negatives(engine, artifacts, args.source, script)
            passed = sum(1 for case in results if case[1])
            line = f"negatives {passed}/{len(results)}{suffix}"
            print(("PASS " if passed == len(results) else "FAILED ") + line)
            return 0 if passed == len(results) else 1
        with open(args.log, "w") as log:
            record = build(engine, artifacts, script, log)
        print(json.dumps(record, indent=2))
        if args.record:
            artifacts["native"] = record
            ARTIFACTS.write_text(json.dumps(artifacts, indent=2) + "\n")
        print(f"PASS native-build {record['volume']} sha256={record['sha256']}{suffix}")
        return 0
    except (BuildError, inputs_module.InputError) as error:
        if error.detail:
            print(f"refused: {error.detail}", file=sys.stderr)
        print(f"FAILED native-build: {error.reason}")
        return 1
    except (engine_module.Skip, engine_module.Refused) as error:
        print(f"FAILED native-build: engine {error.reason}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
