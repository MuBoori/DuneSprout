"""Exercise candidate CI evidence offline, including a partial job rerun."""
from copy import deepcopy
from pathlib import Path
import runpy
import unittest

gate = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/ci/candidate_checks.py"))
SHA = "a" * 40


def record(source, names):
    run = dict(id=1, path=".github/workflows/" + source, head_sha=SHA, event="workflow_dispatch",
               status="completed", conclusion="success", run_attempt=2,
               head_repository={"full_name": "MuBoori/DuneSprout"})
    jobs = []
    for index, name in enumerate(names, 1):
        steps = [dict(name=label, status="completed", conclusion="success")
                 for label in gate["REQUIRED"][name]]
        jobs.append(dict(id=100 + index, run_id=1, run_attempt=index, head_sha=SHA,
                         name=name, status="completed", conclusion="success", steps=steps))
    return run, dict(total_count=len(jobs), jobs=jobs)


class Candidate(unittest.TestCase):
    def setUp(self):
        self.source = "ci.yml"
        self.run, self.page = record(self.source, ["check (ubuntu-latest)", "check (macos-latest)"])

    def check(self):
        return gate["verify"](SHA, self.source, 1, self.run, self.page)

    def test_complete(self):
        self.page["jobs"][1]["steps"].append(
            dict(name="Native build prerequisites (Linux)", status="completed", conclusion="skipped"))
        self.assertEqual(len(self.check()), 2)
        self.run["event"] = "push"
        self.assertEqual(len(self.check()), 2)

    def test_wrong_run(self):
        for key, value in [("id", 2), ("head_sha", "b" * 40), ("path", "ci.yml"),
                           ("head_repository", {"full_name": "other/fork"}),
                           ("status", "queued"), ("conclusion", "cancelled")]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                gate["verify"](SHA, self.source, 1, dict(self.run, **{key: value}), self.page)

    def test_wrong_or_incomplete_jobs(self):
        for mutation in ("absent", "duplicate", "truncated", "different commit", "wrong run",
                         "wrong attempt", "skipped test", "missing test", "failed install", "cancelled"):
            page = deepcopy(self.page)
            job = page["jobs"][1]
            if mutation == "absent":
                page["jobs"].pop()
                page["total_count"] = 1
            elif mutation == "duplicate":
                job["name"] = page["jobs"][0]["name"]
            elif mutation == "truncated":
                page["total_count"] += 1
            elif mutation == "different commit":
                job["head_sha"] = "b" * 40
            elif mutation == "wrong run":
                job["run_id"] = 3
            elif mutation == "wrong attempt":
                job["run_attempt"] = 3
            elif mutation == "skipped test":
                job["steps"][0]["conclusion"] = "skipped"
            elif mutation == "missing test":
                job["steps"].pop()
            elif mutation == "failed install":
                job["steps"].append(dict(name="extra", status="completed", conclusion="failure"))
            else:
                job["conclusion"] = "cancelled"
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                gate["verify"](SHA, self.source, 1, self.run, page)

    def test_install_requires_direct_checkout(self):
        run, page = record("pull-request.yml", ["Clean Linux install"])
        self.assertEqual(len(gate["verify"](SHA, "pull-request.yml", 1, run, page)), 1)
        # A PR run can advertise the head SHA while building a synthetic merge.
        run["event"] = "pull_request"
        with self.assertRaises(ValueError):
            gate["verify"](SHA, "pull-request.yml", 1, run, page)

    def test_profiles_and_audits_are_required(self):
        for job in self.page["jobs"]:
            for label in ("Run opam exec -- dune runtest --force",
                          "Run opam exec -- dune runtest --profile release --force",
                          "Audit the installed switch and the upstream binding version"):
                step = next(step for step in job["steps"] if step["name"] == label)
                step["conclusion"] = "skipped"
                with self.subTest(label=label, runner=job["name"]), self.assertRaises(ValueError):
                    self.check()
                step["conclusion"] = "success"

    def test_unexpected_skips_and_duplicate_results_are_rejected(self):
        steps = self.page["jobs"][0]["steps"]
        steps.append(dict(name="unknown", status="completed", conclusion="skipped"))
        with self.assertRaises(ValueError):
            self.check()
        steps[-1] = steps[0].copy()
        with self.assertRaises(ValueError):
            self.check()


if __name__ == "__main__":
    unittest.main()
