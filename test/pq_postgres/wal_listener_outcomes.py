"""Transport and lifetime controls for the installed PostgreSQL listener."""

from time import monotonic

from wal_stream_fixture import until


def recover_after_refusal(*, running, expect, start_standby, standby_log,
                           stop_primary, start_primary, active_replication,
                           committed, sent_replayed, replication_empty, endpoint):
    message = b"could not connect to the primary server"

    def refusals():
        try:
            return standby_log.read_bytes().count(message)
        except FileNotFoundError:
            return 0

    before = refusals()
    stop_primary()
    try:
        with running({"retry_count": 1, "retry_initial_ms": 8000,
                      "retry_maximum_ms": 8000}) as child:
            start_standby()
            until(lambda: refusals() > before, "The standby did not observe the refused connection")
            if child.poll() is not None:
                raise RuntimeError("Installed listener exited instead of retaining its one retry")
            start_primary()
            until(active_replication, "The same installed listener did not recover after initial refusal")
            fence = committed(4, "listener recovered after TCP refusal")
            until(lambda: sent_replayed(fence), "Retry after initial refusal did not replay committed WAL")
            child.terminate()
            expect(child, 0, "stopped")
            until(replication_empty, "Stopped retry left an upstream sender")
            if endpoint.exists():
                raise RuntimeError("Stopped retry left its socket")
    finally:
        # The surrounding fixture cannot run without its owned primary.
        start_primary()


def abrupt_sender_loss(*, running, expect, start_standby, active_replication,
                       primary_sql, replication_empty, tcp_receipts, endpoint):
    with running() as child:
        start_standby()
        sender = until(active_replication, "Installed listener did not stream before sender-loss control")
        before = tcp_receipts()
        if not sender.isdecimal() or primary_sql(f"SELECT pg_terminate_backend({sender}, 5000)") != "t":
            raise RuntimeError("Could not terminate the owned upstream sender")
        expect(child, 1, "relay_refused")
        until(replication_empty, "Abrupt sender loss left an upstream sender")
        if endpoint.exists() or tcp_receipts() != before:
            raise RuntimeError("Abrupt sender loss allowed another connection or left the listener socket")


def idle_deadline(*, running, expect, replication_empty, tcp_receipts, endpoint):
    before = tcp_receipts()
    started = monotonic()
    with running() as child:
        expect(child, 3, "deadline", timeout=110)
        if monotonic() - started < 90:
            raise RuntimeError("Idle listener exited before its 90-second deadline")
        if endpoint.exists() or tcp_receipts() != before or not replication_empty():
            raise RuntimeError("Idle listener tried an upstream connection or left its socket")
