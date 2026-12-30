"""SIGTERM and SIGINT at each moment of a side of the contract suite: what was started and created is always found again.

A process makes a specification and a side, reads the side and ends both, and sends itself the signal at one line of
contract.py or of the start of a process in subprocess.py: in one process at the first line, in the next at the second,
until one gets to its end without a signal. So no moment is left to luck. Another signal comes while the side says
nothing, and must end it long before the side's own limit.
"""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

import contract
from contract import Side, Stop, kill_listed, processes

# It waits for a line, and goes on when it gets none or nobody reads: a side that nobody ends is still there.
PROGRAM = """trap '' PIPE; echo '{"ready": true}'; read line || while :; do sleep 0.1; done"""
SILENT = "while :; do sleep 0.1; done"
TRACED = {contract.__file__: None, subprocess.__file__: {"__init__", "_execute_child"}}


def one(directory, number, moment):
    """In a process of its own. Status 128 + [number] after the signal, 0 when it ended before that moment, else 1.
    [moment] is a line, or None for half a second after the start of a silent side."""
    passed = 0

    def line(_frame, event, _argument):
        nonlocal passed
        if event == "line":
            passed += 1
            if passed == moment:
                sys.settrace(None)
                os.kill(os.getpid(), number)
        return line

    def call(frame, _event, _argument):
        names = TRACED.get(frame.f_code.co_filename, ())
        return line if names is None or frame.f_code.co_name in names else None

    status = 1
    try:
        signal.signal(signal.SIGINT, signal.default_int_handler)
        Stop.install()
        if moment:
            sys.settrace(call)
        with contract.specification(directory, case="a case") as spec, \
                Side(["/bin/sh", "-c", PROGRAM if moment else SILENT, spec], 20, directory) as side:
            if not moment:
                signal.signal(signal.SIGALRM, lambda *_: os.kill(os.getpid(), number))
                signal.setitimer(signal.ITIMER_REAL, 0.5)
            side.read(lambda _line: side.go())
        sys.settrace(None)
        Stop.act()
        status = 0 if passed < moment else 1
    except SystemExit as stop:
        status = stop.code
    except KeyboardInterrupt:
        status = 128 + signal.SIGINT
    finally:
        os._exit(status)


failures = []
Stop.install()


def tried(number, moment):
    began = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="fw-contract-stop-") as directory:
        # The child holds the other end of the pipe until it ends. Only the read waits, so a stop of this test
        # comes while the child has not been reaped and its number is still its own.
        ended, held = os.pipe()
        child = os.fork()
        if not child:
            one(directory, number, moment)
        try:
            os.close(held)
            try:
                with Stop.waiting():
                    os.read(ended, 1)
            except SystemExit:
                os.kill(child, signal.SIGKILL)
                raise
            finally:
                status = os.waitstatus_to_exitcode(os.waitpid(child, 0)[1])
                os.close(ended)
            took = time.monotonic() - began
            left, files = processes(Path(directory).name), os.listdir(directory)
        finally:
            kill_listed(Path(directory).name)
    if left or files or status not in (0, 128 + number) or took > 10:
        failures.append((number.name, moment))
        print("FAIL", number.name, "at line", moment, "status", status, f"after {took:.1f} s, left", list(left.values()), files, flush=True)
    return status


for number in (signal.SIGTERM, signal.SIGINT):
    assert tried(number, None) != 0, "the silent side ended by itself"
    moment = 1
    while tried(number, moment) != 0:
        moment += 1
        assert moment < 2000, "no end"
    print(number.name, "at each of", moment - 1, "lines", flush=True)
assert not failures, f"{len(failures)} moments"
