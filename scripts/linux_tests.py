#!/usr/bin/env python3
"""Runs the test suites on Linux in throwaway containers of a local Docker engine.

    linux_tests.py suites --native-volume V --stage-volume V --pq-volume V [options] [DUNE-ARGUMENT...]
    linux_tests.py guard [options]

"suites" builds a committed revision and runs dune with the arguments given (by
default: runtest --force), once for each --profile and --backend. "guard" runs
test/process/linux_guard_cases.sh and the process guard's mutants, under
Docker's default seccomp filter and without one; it needs only the image.

docs/development.md says what the image and the volumes hold and how they are
made. This script checks that they exist and never pulls, builds or changes
them. Containers have no network, no bind mount and no capability but the one
that --user names. The source goes in as a "git archive" stream, so changes
that are not committed are not tested. Only containers and volumes that carry
this run's own label are removed.

Exit status: 0 when every run passed, 1 when one failed or something that the
run made could not be listed or removed, 2 for wrong arguments, 3 when Docker,
the image, a volume or the revision is missing, 130 when stopped by SIGINT,
SIGTERM or SIGHUP, which also removes what the run made.
No CI runs this: its result says something only about the run that printed it.
"""
import argparse
import os
from pathlib import Path
import secrets
import shlex
import shutil
import signal
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
IMAGE = "buildpack-deps:trixie"
LABEL = "framework-linux-tests"
NATIVE, PQ, STAGE = "/work/src/.postgres", "/opt/framework-pq", "/opt/framework-stage"
STOPS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
USERS = {"ordinary": ("1000:1000", ()), "root": ("0:0", ()), "root-chown": ("0:0", ("CHOWN",))}
PASSWD = "fwtest:x:1000:1000::/work/home:/bin/sh\n"  # PostgreSQL wants a name for its user

# The environment of the stage and of the native build. $1 is the dune profile.
SUITES = f"""set -eu
profile=$1; shift
N={NATIVE}
export HOME=/work/home TMPDIR=/work/tmp OPAMROOT={STAGE}/opam-root OPAMROOTISOK=1 OPAMNOENVNOTICE=1 OPAMCOLOR=never
export LC_ALL=C.UTF-8 NO_COLOR=1 TERM=dumb DUNE_CACHE=disabled STAGE={STAGE}
mkdir -p "$HOME" "$TMPDIR"; chmod 700 "$HOME" "$TMPDIR"
export OPAM_SWITCH_PREFIX={STAGE}/opam-root/fw
export PATH="$N/install/bin:$OPAM_SWITCH_PREFIX/bin:{STAGE}/bin:$PATH"
export CAML_LD_LIBRARY_PATH="$OPAM_SWITCH_PREFIX/lib/stublibs:$OPAM_SWITCH_PREFIX/lib/ocaml/stublibs"
export FRAMEWORK_OPENSSL_PREFIX=$N/openssl FRAMEWORK_ARGON2_PREFIX=$N/argon2 PG_BINDIR=$N/install/bin
export PKG_CONFIG_PATH=$N/install/lib/pkgconfig:$N/openssl/lib/pkgconfig LD_LIBRARY_PATH=$N/install/lib
cd /work/src
uname -srm; postgres --version
exec dune "$@" --root . --profile "$profile" -j 3
"""
GUARD = """cd /work/src
export HOME=/work TMPDIR=/work
sh test/process/linux_guard_cases.sh /work/src
"""


class Missing(Exception):
    """Something this script needs is not there: exit 3."""


def ignore_stops():
    """For the last cleanup. Closing a terminal can send several signals, and none may end it half way."""
    for number in STOPS:
        signal.signal(number, signal.SIG_IGN)


def stop(*_):
    """Ends the run through that cleanup."""
    ignore_stops()
    sys.exit(130)


def docker(*arguments, **more):
    return subprocess.run(["docker", *arguments], **more)


def asked(*arguments):
    return docker(*arguments, capture_output=True, text=True)


def git(options, *arguments):
    """For the checkout that was asked for, whatever GIT_DIR and the like say."""
    return {"args": ["git", "-C", options.source, *arguments],
            "env": {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}}


def needed(options):
    """Refuses before anything is created."""
    if not shutil.which("docker"):
        raise Missing("there is no docker command on PATH")
    if asked("version", "--format", "{{.Server.Version}}").returncode:
        raise Missing("the Docker engine does not answer")
    if asked("image", "inspect", options.image).returncode:
        raise Missing(f"the image {options.image} is not present locally; this script does not pull it")
    for name in ("native_volume", "stage_volume", "pq_volume"):
        # Docker would create a missing volume, empty.
        if (volume := getattr(options, name, None)) and asked("volume", "inspect", volume).returncode:
            raise Missing(f"--{name.replace('_', '-')}: there is no volume {volume}")
    found = subprocess.run(**git(options, "rev-parse", "--verify", "--quiet", "--end-of-options",
                                 options.revision + "^{commit}"), capture_output=True, text=True)
    if found.returncode:
        raise Missing(f"{options.revision} is no commit of {options.source}")
    return found.stdout.strip()


class Containers:
    """What this run creates, and nothing else, has its label."""

    def __init__(self, image):
        self.image, self.name, self.count = image, f"{LABEL}-{secrets.token_hex(6)}", 0
        self.label = f"{LABEL}={self.name}"
        self.problems = []  # of listing and removing

    def __enter__(self):
        return self

    def __exit__(self, *_):
        ignore_stops()
        self.remove()

    def remove(self):
        """Tries both kinds, whatever happens to the first."""
        for kind, listing, removal in (("containers", ("ps", "-aq"), ("rm", "-f")),
                                       ("volumes", ("volume", "ls", "-q"), ("volume", "rm"))):
            listed = asked(*listing, "--filter", f"label={self.label}")
            names = listed.stdout.split()
            if listed.returncode:
                self.problems.append(f"could not list its {kind} (label {self.label})")
            elif names and asked(*removal, *names).returncode:
                self.problems.append(" ".join([f"could not remove its {kind}", *names]))

    def made(self, *arguments, **more):
        """A command that must succeed before a suite can start."""
        done = docker(*arguments, **more)
        if done.returncode:
            raise Missing(f"docker {arguments[0]} failed with status {done.returncode}")

    def volume(self):
        self.count += 1
        name = f"{self.name}-{self.count}"
        self.made("volume", "create", "--label", self.label, name, stdout=subprocess.DEVNULL)
        return name

    def options(self, seccomp, user, capabilities=()):
        return ["--pull=never", "--network", "none", "--cap-drop", "ALL", *(f"--cap-add={name}" for name in capabilities),
                *(["--security-opt", "seccomp=unconfined"] if seccomp == "unconfined" else []),
                "--label", self.label, "--user", user]

    def start(self, seconds, *options):
        """A container that ends by itself, also when this script is killed."""
        self.count += 1
        name = f"{self.name}-{self.count}"
        self.made("run", "-d", "--name", name, "--init", "--cpus", "3", "--pids-limit", "2048", *options, self.image,
                  "sleep", str(seconds), stdout=subprocess.DEVNULL)
        return name

    def put(self, name, path, text, *options):
        """Adds the text to a file in the container."""
        self.made("exec", "-i", *options, name, "sh", "-c", 'cat >> "$1"', "sh", path, input=text.encode())

    def source(self, name, options, commit):
        with subprocess.Popen(**git(options, "archive", commit), stdout=subprocess.PIPE) as archive:
            self.made("exec", "-i", name, "tar", "-x", "-C", "/work/src", "--no-same-owner", stdin=archive.stdout)
            archive.stdout.close()
        if archive.returncode:
            raise Missing(f"git archive failed with status {archive.returncode}")


def suites(box, options, commit):
    user, capabilities = USERS[options.user]
    for profile in options.profile or ["dev"]:
        for backend in options.backend or ["default"]:
            work = box.volume()
            mounts = ["-v", f"{work}:/work", "-v", f"{options.native_volume}:{NATIVE}:ro"]
            if options.user == "ordinary":  # a new volume belongs to root
                box.made("run", "--rm", *box.options("default", "0:0", ("CHOWN",)), *mounts, options.image,
                         "chown", user, "/work", "/work/src")
            else:
                box.made("run", "--rm", *box.options("default", "0:0"), *mounts, options.image, "true")
            name = box.start(options.seconds, *box.options(options.seccomp, user, capabilities), *mounts,
                             "--security-opt", "no-new-privileges", "--memory", "4g", "--memory-swap", "4g",
                             "--shm-size", "512m", "-v", f"{options.stage_volume}:{STAGE}:ro",
                             "-v", f"{options.pq_volume}:{PQ}:ro",
                             *([] if backend == "default" else ["--env", f"EIO_BACKEND={backend}"]))
            box.put(name, "/etc/passwd", PASSWD, "--user", "0:0")
            box.source(name, options, commit)
            box.put(name, "/work/run.sh", SUITES)
            arguments = options.dune or ["runtest", "--force"]
            status = docker("exec", name, "sh", "/work/run.sh", profile, *arguments).returncode
            yield (f"{profile}, backend {backend}, user {options.user}, seccomp {options.seccomp}: "
                   + shlex.join(["dune", *arguments])), status
            box.remove()


def guard(box, options, commit):
    # no-new-privileges stays off: under it no test could tell whether the guard sets it.
    for seccomp in ("default", "unconfined"):
        name = box.start(options.seconds, *box.options(seccomp, "1000:1000"), "--memory", "2g", "--memory-swap", "2g",
                         "--tmpfs", "/work:exec,uid=1000,mode=700,size=1g")
        box.made("exec", name, "mkdir", "/work/src")
        box.source(name, options, commit)
        box.put(name, "/work/run.sh", GUARD)
        status = docker("exec", name, "sh", "/work/run.sh").returncode
        # The container's own two processes and this ps, and nothing that a test left.
        listed = asked("exec", name, "ps", "-eo", "args=")
        left = [line for line in listed.stdout.splitlines()
                if line.strip() not in (f"/sbin/docker-init -- sleep {options.seconds}", f"sleep {options.seconds}",
                                        "ps -eo args=")]
        if listed.returncode or left:
            print("left running:", left or "unknown", flush=True)
            status = status or 1
        yield f"guard, seccomp {seccomp}", status
        box.remove()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--revision", default="HEAD", help="the commit to test (default HEAD)")
    common.add_argument("--source", type=Path, default=ROOT, help="the Git checkout (default: this one)")
    common.add_argument("--image", default=IMAGE, help=f"a local image (default {IMAGE})")
    common.add_argument("--seconds", type=int, default=21600, help="how long a container may live (default 21600)")
    full = commands.add_parser("suites", parents=[common], allow_abbrev=False, help="dune, with PostgreSQL and the native build")
    full.add_argument("--native-volume", required=True, help=f"mounted read-only at {NATIVE}")
    full.add_argument("--stage-volume", required=True, help=f"mounted read-only at {STAGE}")
    full.add_argument("--pq-volume", required=True, help=f"mounted read-only at {PQ}")
    full.add_argument("--profile", action="append", choices=("dev", "release"), help="may be repeated (default dev)")
    full.add_argument("--backend", action="append", choices=("default", "posix", "io-uring"),
                      help="EIO_BACKEND, may be repeated (default: Eio's own choice)")
    full.add_argument("--user", choices=USERS, default="ordinary")
    full.add_argument("--seccomp", choices=("default", "unconfined"), default="unconfined",
                      help="Docker's default filter refuses io_uring (default unconfined)")
    full.add_argument("dune", nargs="*", help="put -- before arguments that begin with a dash")
    commands.add_parser("guard", parents=[common], allow_abbrev=False, help="the process guard's own cases and mutants")
    options = parser.parse_args()
    if options.seconds < 1:
        parser.error("--seconds must be positive")
    # So that a stop also removes the containers. Under nohup the end of the terminal is no stop.
    for number in STOPS:
        if signal.getsignal(number) != signal.SIG_IGN:
            signal.signal(number, stop)
    results, box = [], Containers(options.image)
    try:
        commit = needed(options)
        print("revision", commit, flush=True)
        with box:
            for name, status in {"suites": suites, "guard": guard}[options.command](box, options, commit):
                results.append(status)
                print(f"{'passed' if status == 0 else f'FAILED with status {status}'}: {name}", flush=True)
    except Missing as reason:
        print("linux_tests.py:", reason, file=sys.stderr)
        return 3
    finally:
        for problem in box.problems:
            try:
                print("linux_tests.py:", problem, file=sys.stderr, flush=True)
            except OSError:
                pass  # the terminal is gone
    return 1 if any(results) or not results or box.problems else 0


if __name__ == "__main__":
    sys.exit(main())
