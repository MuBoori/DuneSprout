# Bounded PostgreSQL WAL receiver supervision on loopback

Use `--supervise` with the [physical WAL qualification command](pq-postgres-wal-transport-prerequisites.md#physical-startup-and-authentication-fixture)
to run a separate disposable PostgreSQL 19 primary and standby.

The supervisor owns the private Unix socket and runs at most one relay.
It pins the owned standby postmaster using its PID file identity and startup
time. Each connection needs a unique receiver child of that same postmaster
and must pass the relay's kernel PID and UID check before upstream TCP.
The distinct supervised relay also needs a one-shot grant through an inherited
pipe. Process creation can finish after stop or deadline. A child in either
case receives EOF and exits before reading startup or opening upstream TCP.
The relay independently checks the shared monotonic deadline when it receives
a grant.
The upstream endpoint, system ID and timeline are fixed for the lifetime.

The fixture admits at most five connections in 90 seconds. Refusal or relay
loss applies exponential backoff beginning at 200 ms and capped at 800 ms.
The attempt budget is never replenished. Exhaustion closes the listener.
Explicit stop stops issuing grants, terminates and reaps any earlier admitted
child with a bounded kill fallback, and removes the owned socket. A process-creation call that
fails to return within the shutdown budget reports a cleanup failure and its
grant stays withheld. An upstream error cannot
authorize a fallback endpoint, standby restart, reseed or timeline change.

The qualification exercises an unidentified local connection, real upstream
backend termination, replay through a fresh sender, and exhaustion when the
owned replication role is revoked. It verifies the standby receive position
stays behind the blocked marker's fence. After restoration of the fixture
role, a new explicitly authorized lifetime replays the retained marker and
is stopped while a sender is active. A separate stop at the receiver
identification boundary checks that a canceled admission opens no upstream
sender. Further controls delay actual process creation beyond stop or deadline
and verify each ungated child exits, is reaped, and generates no primary TCP
receipt. A valid grant delivered to an already expired relay also fails before
upstream TCP.

Production packaging and multi-host supervision remain open.
