"""Only closed outcomes may cross the benchmark's process-output boundary."""
import json

from benchmark_outcomes import ERROR_EXIT, classify, summarize


def response(**fields):
    return json.dumps(dict(schema_version=1, operation="queue:submit", **fields)).encode()


success = response(ok=True, data=dict(status="committed", phase="waiting", receipt_present=False))
assert classify(0, success) == "committed"
assert classify(4, success) == "unrecognized_response"
for code, status in ERROR_EXIT.items():
    env = response(ok=False, error=dict(code=code, message="private fixture message"))
    assert classify(status, env) == code
    assert classify(0, env) == "unrecognized_response"
for body in (b"untrusted raw output", b"\xff", b"[]", b"{}", b"x"*8193,
             response(ok=False, error=dict(code="private-fixture-marker", message="private")),
             response(ok=False, error=dict(code=["untrusted"]))):
    assert classify(4, body) == "unrecognized_response"
assert classify(0, response(ok=True, data=dict(status="committed", phase="waiting", receipt_present=0))) == "unexpected_success"
assert classify(0, b'{"schema_version":true,"operation":"queue:submit","ok":true}') == "unrecognized_response"
warmup = summarize(0, [("committed", .1), ("unavailable", 1.1), ("unavailable", 1.2)], 2.)
assert warmup == dict(trial=0, attempts=3, successes=1, outcomes={"committed":1, "unavailable":2},
                      successful_rps=.5, success_p95_ms=100.)
cold = summarize(1, [("commit_unknown", .1)], 1.)
assert cold["outcomes"] == {"commit_unknown":1} and cold["successes"] == 0 and cold["success_p95_ms"] is None
print("Queue benchmark classifies fixed CLI outcomes and suppresses unknown content")
