"""Read the active GitHub rulesets for DuneSprout main without changing them."""
import json
from pathlib import Path
import runpy
import subprocess
import sys


candidate = runpy.run_path(str(Path(__file__).with_name("candidate_checks.py")))
REPO = candidate["REPO"]
CONTEXTS = {"GitHub no-reply emails", candidate["INSTALL"], candidate["LINUX"], candidate["MAC"]}
ACTIONS = 15368


def missing(pages):
    """Combine applicable rules returned by the branch rules endpoint."""
    if not isinstance(pages, list) or not pages or not all(isinstance(p, list) for p in pages):
        raise ValueError("invalid rules pages")
    required = set()
    approval = strict = False
    for page in pages:
        for rule in page:
            if not isinstance(rule, dict) or not isinstance(rule.get("type"), str):
                raise ValueError("invalid rule")
            if rule["type"] not in ("pull_request", "required_status_checks"):
                continue
            params = rule.get("parameters")
            if not isinstance(params, dict):
                raise ValueError("missing rule parameters")
            if rule["type"] == "pull_request":
                count = params.get("required_approving_review_count")
                approval |= type(count) is int and count >= 1
                continue
            checks = params.get("required_status_checks")
            if not isinstance(checks, list):
                raise ValueError("invalid required checks")
            for check in checks:
                if not isinstance(check, dict) or not isinstance(check.get("context"), str):
                    raise ValueError("invalid check")
                source = check.get("integration_id")
                if type(source) is int and source == ACTIONS and check["context"] in CONTEXTS:
                    required.add(check["context"])
                    strict |= params.get("strict_required_status_checks_policy") is True
    gaps = sorted(CONTEXTS - required)
    if not approval:
        gaps.append("approval")
    if not strict:
        gaps.append("up-to-date branch")
    return gaps


def main():
    response = subprocess.run(
        ["gh", "api", "--hostname", "github.com", "--paginate", "--slurp",
         f"repos/{REPO}/rules/branches/main"],
        capture_output=True, check=True, timeout=60)
    gaps = missing(json.loads(response.stdout))
    if gaps:
        sys.exit("Main rulesets missing " + ", ".join(gaps))
    print("Main rulesets require the four Actions checks, an up-to-date branch and approval.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError):
        sys.exit("Could not verify main rulesets")
