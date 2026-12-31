"""Observe both pools while the disposable session gate is locked."""
import time


def wait_for_pair(futures, submit, waiting):
    # Accept is shared. One domain can take all eight sockets, hold its
    # only backend and refuse every other GET because it has no waiters.
    # Only offer a fresh anonymous GET after a definite overload refusal.
    # Never replay a pending operation or accept fewer than two real locks.
    deadline = time.monotonic() + 5
    extra = 0
    while waiting() != "2":
        assert time.monotonic() < deadline, "database condition not reached"
        done = [future for future in futures if future.done()]
        if done and len(futures) - len(done) < 2:
            assert all(future.result()[0] == 503 for future in done), "unexpected result before unlock"
            assert extra < 32, "database gate still has fewer than two waiters after 32 extra probes"
            futures.append(submit())
            extra += 1
        time.sleep(0.02)
