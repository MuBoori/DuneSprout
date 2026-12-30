"""Fixed public classifications for one fresh queue:submit invocation."""
from collections import Counter
import json
from math import ceil


ERROR_EXIT = {
    "invalid_environment": 2, "invalid_configuration": 2, "missing_configuration": 2,
    "invalid_input": 2, "invalid_job_registry": 2, "production_guard": 3,
    "conflict": 4, "indeterminate": 4, "full": 4, "commit_unknown": 4, "unavailable": 4,
}
EXPECTED = {"status": "committed", "phase": "waiting", "receipt_present": False}


def classify(returncode, stdout):
    """Never return subprocess text, error messages, identifiers or unknown codes."""
    if not stdout or len(stdout) > 8192:
        return "unrecognized_response"
    try:
        data = json.loads(stdout)
    except (ValueError, RecursionError):
        return "unrecognized_response"
    if not isinstance(data, dict) or type(data.get("schema_version")) is not int or data["schema_version"] != 1:
        return "unrecognized_response"
    if data.get("operation") != "queue:submit":
        return "unrecognized_response"
    if returncode == 0 and data.get("ok") is True:
        result = data.get("data")
        if result == EXPECTED and result["receipt_present"] is False:
            return "committed"
        return "unexpected_success"
    error = data.get("error")
    if data.get("ok") is False and isinstance(error, dict):
        code = error.get("code")
        if isinstance(code, str) and code in ERROR_EXIT and returncode == ERROR_EXIT[code]:
            return code
    return "unrecognized_response"


def summarize(trial, results, seconds):
    counts = Counter(outcome for outcome, _ in results)
    successful = sorted(elapsed for outcome, elapsed in results if outcome == "committed")
    return dict(trial=trial, attempts=len(results), outcomes=dict(sorted(counts.items())),
                successes=len(successful), successful_rps=len(successful) / seconds,
                success_p95_ms=1000 * successful[ceil(.95 * len(successful))-1] if successful else None)
