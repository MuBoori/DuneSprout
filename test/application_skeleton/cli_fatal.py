"""Exercise the fatal CLI boundary without displaying an escaped diagnostic."""
import os
from pathlib import Path
import re
import resource
import signal
import subprocess
import sys
import tempfile


FATAL = b"internal_error: Command failed unexpectedly\n"
# With OS entropy available the fixed line gains an invocation reference.
REFERENCE = re.compile(rb"\Ainternal_error: Command failed unexpectedly \(reference [0-9a-f]{32}\)\n\Z")


def assert_fatal(result, name, reference=False):
    assert result.returncode == 125, (name, result.returncode)
    assert result.stdout == b"", f"{name} wrote unexpected stdout"
    if reference:
        assert REFERENCE.match(result.stderr), f"{name} did not emit the referenced fatal diagnostic"
    else:
        assert result.stderr == FATAL, f"{name} did not emit the fixed fatal diagnostic"


def capped_run(command, cwd, env):
    # A write to the separate stdout file fails in real command evaluation.
    with tempfile.TemporaryFile() as stdout:
        result = subprocess.run(command, cwd=cwd, env=env, stdout=stdout,
                                stderr=subprocess.PIPE, preexec_fn=refuse_file_output, timeout=10)
        stdout.seek(0)
        result.stdout = stdout.read()
    return result


def refuse_file_output():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))


def unavailable_stderr(command, cwd, env, *, name, cap_stdout=False):
    def ignore_closed_pipe():
        refuse_file_output()
        signal.signal(signal.SIGPIPE, signal.SIG_IGN)

    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        stdout_target = stdout if cap_stdout else subprocess.PIPE
        result = subprocess.run(command, cwd=cwd, env=env, stdout=stdout_target, stderr=stderr,
                                preexec_fn=refuse_file_output, timeout=10)
        assert result.returncode == 125, (name, "unwritable stderr file", result.returncode)
        assert stderr.tell() == 0 and stdout.tell() == 0 and not result.stdout

        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run(command, cwd=cwd, env=env, stdout=stdout_target, stderr=writer,
                                    preexec_fn=ignore_closed_pipe, timeout=10)
        finally:
            os.close(writer)
        assert result.returncode == 125, (name, "closed stderr pipe with SIGPIPE ignored", result.returncode)
        assert stdout.tell() == 0 and not result.stdout


def invalid_backend(executable, env, *, name):
    with tempfile.TemporaryDirectory(prefix="fw-cli-fatal-") as work:
        # This value is deliberately unsupported by Eio. Backend selection
        # fails before an Eio environment, asset scope, or listener exists.
        settings = dict(env, FRAMEWORK_ENV="test", EIO_BACKEND="test_private_marker_a1",
                        OCAMLRUNPARAM="b")
        def call(*arguments):
            return subprocess.run([executable, *arguments], cwd=work, env=settings,
                                  capture_output=True, timeout=10)

        args = ["serve", "--port", "0"]
        assert_fatal(call(*args), name)
        unavailable_stderr([executable, *args], work, settings, name=name)
        help_output = call("serve", "--help=plain")
        assert help_output.returncode == 0 and b"--port" in help_output.stdout and help_output.stderr == b""
        version = call("--version")
        assert version.returncode == 0 and version.stdout.strip() and version.stderr == b""
        parser_error = call("serve", "--unknown-fatal-fixture-option")
        assert parser_error.returncode == 124 and parser_error.stdout == b""
        assert b"--unknown-fatal-fixture-option" in parser_error.stderr and FATAL not in parser_error.stderr
        assert not list(Path(work).iterdir()), f"{name} created files on fatal exit"


def capped_preview(executable, env):
    command = [executable, "fatal-preview", "--preview", "--json"]
    settings = dict(env, OCAMLRUNPARAM="b")
    with tempfile.TemporaryDirectory(prefix="fw-generator-fatal-") as work:
        # The preview itself has no permission to create a destination.
        assert_fatal(capped_run(command, work, settings), "framework-new", reference=True)
        unavailable_stderr(command, work, settings, name="framework-new", cap_stdout=True)
        # An unsupported Eio backend leaves no entropy: the original line.
        broken = dict(settings, EIO_BACKEND="test_private_marker_a1")
        assert_fatal(capped_run(command, work, broken), "framework-new without entropy")
        assert not list(Path(work).iterdir()), "framework-new created a preview destination"


def capped_demo(executable, env):
    command = [executable, "routes", "--json"]
    settings = dict(env, FRAMEWORK_ENV="test", OCAMLRUNPARAM="b")
    with tempfile.TemporaryDirectory(prefix="fw-cli-fatal-") as work:
        assert_fatal(capped_run(command, work, settings), "framework-demo", reference=True)
        unavailable_stderr(command, work, settings, name="framework-demo", cap_stdout=True)
        assert not list(Path(work).iterdir()), "framework-demo created files on fatal exit"


def capped_starter(executable, env):
    # A generated starter carries the invocation reference too; an
    # unsupported Eio backend (invalid_backend) keeps the original line.
    command = [executable, "inspect", "--json"]
    settings = dict(env, FRAMEWORK_ENV="test", OCAMLRUNPARAM="b")
    with tempfile.TemporaryDirectory(prefix="fw-cli-fatal-") as work:
        assert_fatal(capped_run(command, work, settings), "generated starter", reference=True)
        unavailable_stderr(command, work, settings, name="generated starter", cap_stdout=True)
        broken = dict(settings, EIO_BACKEND="test_private_marker_a1")
        assert_fatal(capped_run(command, work, broken), "generated starter without entropy")
        assert not list(Path(work).iterdir()), "generated starter created files on fatal exit"


if __name__ == "__main__":
    demo, generator = (Path(arg).resolve() for arg in sys.argv[1:])
    invalid_backend(demo, os.environ, name="framework-demo")
    capped_demo(demo, os.environ)
    capped_preview(generator, os.environ)
