"""The rest of a child's output, for tests that read some of it with readline()."""
import subprocess
import threading
import time


def rest(child, seconds=30):
    """(stdout, stderr) of `child` from where the reads so far stopped to the end of both. Closes its input meanwhile,
    waits for its exit, and raises TimeoutExpired when all that takes longer than `seconds`, also when the input still
    holds text that the child does not take.

    After a readline(), communicate() must not be used: it reads the descriptor itself, so it loses, without an
    error, whatever Python had already buffered behind that line. A check that "nothing more was printed" then
    passes although there was more. This reads through the same objects, both at once, so neither can fill up. A second call gives
    empty outputs, so it can also clean up a child that was killed.
    """
    until, got, failed = time.monotonic() + seconds, {}, []

    def close():
        try:
            child.stdin.close()
        except BrokenPipeError:
            pass
        except Exception as error:
            failed.append(error)

    def read(name):
        try:
            got[name] = getattr(child, name).read()
        except Exception as error:  # shown below, not in this thread
            failed.append(error)

    threads = [threading.Thread(target=read, args=(name,), daemon=True)
               for name in ("stdout", "stderr") if getattr(child, name)]
    if child.stdin and not child.stdin.closed:
        threads.append(threading.Thread(target=close, daemon=True))
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(max(0, until - time.monotonic()))
    if any(thread.is_alive() for thread in threads):
        raise subprocess.TimeoutExpired(child.args, seconds)
    if failed:
        raise failed[0]
    child.wait(max(0, until - time.monotonic()))
    return got.get("stdout"), got.get("stderr")
