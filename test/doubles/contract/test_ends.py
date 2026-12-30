"""Every way out of the two drivers of the contract suite but SIGKILL, which no program can handle: a driver that gets
SIGTERM or SIGINT stops and reaps what it started and removes its directories, and one whose real side was killed fails
that case and still prints the table. test_stop.py does the same for one side alone, at each line; it is stopped here too.

    test_ends.py CALLS HELPER SERVER OPENSSL_PREFIX RUNS GUARD FIXTURE [MOMENTS]

MOMENTS is the number of moments at which each driver is stopped, spread evenly over its first seconds (8).

    test_ends.py --after-start PART DRIVER [ARGUMENT]...

is for this test: the driver, which gets SIGTERM just when it has started a process with PART in its command line.

    test_ends.py --failing-cleanup DRIVER [ARGUMENT]...

too: the driver, each of whose cleanups does its work and then fails, once a signal has come.
"""
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import contract
from contract import Stop, kill_listed, processes


def signalled(part, driver, arguments):
    """Runs a driver in this process. Its Popen has not yet returned when the signal comes. Many programs soon end when
    their pipes do, so it does not look for the process that was started, but whether the driver has reaped it."""
    class Popen(subprocess.Popen):
        sent = None

        def __init__(self, command, *others, **options):
            super().__init__(command, *others, **options)
            if Popen.sent is None and part in " ".join(map(str, command)):
                Popen.sent = self
                print("SIGTERM after the start of", part, flush=True)
                os.kill(os.getpid(), signal.SIGTERM)

    subprocess.Popen, sys.argv = Popen, [driver, *arguments]
    try:
        runpy.run_path(driver, run_name="__main__")
    finally:
        if Popen.sent is None or Popen.sent.returncode is None:
            sys.exit(f"lost, or never started: {part}")


def failing(driver, arguments):
    """Runs a driver in this process. The first failure is one of a case, and the last one comes behind all cases."""
    def fails(cleanup):
        def act(*given, **options):
            cleanup(*given, **options)
            if signal.getsignal(signal.SIGTERM) == signal.SIG_IGN and not options.get("ignore_errors"):
                print("a cleanup fails", flush=True)
                raise OSError("injected")
        return act

    contract.emptied, shutil.rmtree, sys.argv = fails(contract.emptied), fails(shutil.rmtree), [driver, *arguments]
    runpy.run_path(driver, run_name="__main__")


if sys.argv[1] == "--after-start":
    signalled(sys.argv[2], sys.argv[3], sys.argv[4:])
    sys.exit()
if sys.argv[1] == "--failing-cleanup":
    failing(sys.argv[2], sys.argv[3:])
    sys.exit()

calls, helper, server, prefix, runs, guard, fixture = sys.argv[1:8]
MOMENTS = int(sys.argv[8]) if len(sys.argv) > 8 else 8
HERE = Path(__file__).resolve().parent
# Enough cases that wait for real limits, so that the driver is still at work.
DRIVERS = {"calls": [HERE / "test_calls.py", calls, helper, server, prefix, "silence until", "drips"],
           "runs": [HERE / "test_runs.py", runs, guard, fixture, "silence", "drips"],
           "stop": [HERE / "test_stop.py"]}
STARTS = {"calls": [" plan", " genpkey ", "pq_fixture_server", " answers ", " real ", " double "],
          "runs": [" plan", " real ", " double "]}
REAL = ".exe real "
# The side of test_stop.py that says nothing. Its own timer ends it after half a second, so the stop has
# that long; a later side can end between listing and stop.
SILENT = "/bin/sh -c while :"
SECONDS = 4  # in which the moments lie: from before the first line of a driver to its first cases
running, ending = set(), False


def ends(name, act, before=()):
    """Runs a driver in a directory of its own and calls [act]; its status and output."""
    with tempfile.TemporaryDirectory(prefix="fw-contract-ends-") as directory:
        mark = Path(directory).name
        child = subprocess.Popen([sys.executable, "-B", *map(str, (*before, *DRIVERS[name]))], stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True, env={**os.environ, "TMPDIR": directory})
        running.add(child)
        try:
            if ending:
                child.kill()
            act(child, mark)
            output, _ = child.communicate(timeout=60)
            time.sleep(0.2)
            left, files = processes(mark), os.listdir(directory)
            assert not left and not files, (name, "left", left, files, output[-1500:])
            return child.returncode, output
        finally:
            # Nothing is sent to a driver that has been reaped: its number may be another process by now.
            child.kill()
            child.wait(timeout=20)
            running.discard(child)
            kill_listed(mark)


def once_listed(part, then):
    """Does it as soon as a process of the driver with [part] in its command line is listed."""
    def act(child, mark):
        until = time.monotonic() + 60
        while not any(part in command for command in processes(mark).values()):
            assert time.monotonic() < until and child.poll() is None, "no case began"
        then(child, mark)
    return act


def sends(number):
    return lambda child, _mark: child.send_signal(number)


def after(seconds):
    def act(child, _mark):
        try:
            child.wait(seconds)
        except subprocess.TimeoutExpired:
            child.send_signal(signal.SIGTERM)
    return act


def stopped(status, output):
    # Before its first lines have run a driver ends by the signal itself, and has made nothing.
    return status == 143 or status == -signal.SIGTERM and not output


def ended_once(status, output):
    """The failures are shown, and no case is begun after the one that was stopped."""
    first, _, rest = output.partition("FAIL after the stop: ")
    return status == 143 and "a cleanup fails" in first and "PASS " not in rest and rest.count("FAIL after the stop: ") == 1


tests = [("stop", f"{number.name} while a side says nothing", once_listed(SILENT, sends(number)), (),
          lambda status, _output, number=number: status == 128 + number) for number in (signal.SIGTERM, signal.SIGINT)]
for name in STARTS:
    for number in (signal.SIGTERM, signal.SIGINT):
        tests.append((name, number.name, once_listed(REAL, sends(number)), (),
                      lambda status, _output, number=number: status == 128 + number))
    tests.append((name, "a real side that is killed", once_listed(REAL, lambda _child, mark: kill_listed(mark, REAL)), (),
                  lambda status, output: status == 1 and "\nFAIL " in "\n" + output and "Not compared:" in output
                  and " 1 failed." in output))
    tests.append((name, "SIGTERM and then cleanups that fail", once_listed(REAL, sends(signal.SIGTERM)),
                  (HERE / "test_ends.py", "--failing-cleanup"), ended_once))
    for part in STARTS[name]:
        tests.append((name, f"SIGTERM after the start of{part if part[0] == ' ' else ' ' + part}", lambda _child, _mark: None,
                      (HERE / "test_ends.py", "--after-start", part),
                      lambda status, output: status == 143 and "SIGTERM after the start of" in output))
    tests += [(name, f"SIGTERM after {SECONDS * index / MOMENTS:.3f} s", after(SECONDS * index / MOMENTS), (), stopped)
              for index in range(MOMENTS)]


def tried(name, what, act, before, check):
    try:
        status, output = ends(name, act, before)
        assert check(status, output), (status, output[-1500:])
        return True, f"PASS {name} {what}"
    except (AssertionError, subprocess.SubprocessError, OSError) as error:
        return False, f"FAIL {name} {what} {str(error)[:1500]}"


Stop.install()
failures, pool = 0, ThreadPoolExecutor(4)
try:
    done = as_completed([pool.submit(tried, *test) for test in tests])
    for _ in tests:
        with Stop.waiting():
            test = next(done)
        passed, text = test.result()
        failures += not passed
        print(text, flush=True)
finally:
    ending = True
    for child in list(running):
        child.kill()
    pool.shutdown(cancel_futures=True)
assert not failures, f"{failures} of {len(tests)} failed"
