"""Exercise candidate CI evidence offline, including a partial job rerun."""
from copy import deepcopy
from pathlib import Path
import runpy
import unittest

gate = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/ci/candidate_checks.py"))
SHA = "a" * 40
DIGEST = "b" * 64


class SourceArchive(unittest.TestCase):
    def setUp(self):
        self.step = '##[group]Run archive="$RUNNER_TEMP/framework.tar"'
        self.record = f"{DIGEST}  /home/runner/work/_temp/framework.tar"

    def verify(self, lines):
        log = "".join("2026-12-31T00:49:57.0920502Z " + line + "\r\n" for line in lines)
        gate["verify_source_log"](log.encode(), SHA, DIGEST)

    def test_uses_checkout_and_checksum_before_docker(self):
        self.verify([SHA, self.step, "shell: /bin/bash", "##[endgroup]", SHA, self.record,
                     "#0 building with docker"])

    def test_rejects_missing_or_ambiguous_archive_binding(self):
        prefix = [self.step, "##[endgroup]"]
        for lines in ([], [SHA, self.record], prefix, prefix + [SHA],
                      prefix + ["c"*40, self.record],
                      prefix + [SHA, self.record.replace(DIGEST, "c"*64)],
                      prefix + [SHA, self.record + ".other"],
                      prefix + ["#0 building", SHA, self.record],
                      [self.step] + prefix + [SHA, self.record],
                      (prefix + [SHA, self.record]) * 2):
            with self.subTest(lines=lines), self.assertRaises(ValueError):
                self.verify(lines)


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

    def test_older_matrix_without_cutover_or_restore_is_insufficient(self):
        for profile in ("dev", "release"):
            for index, label in (
                (0, f"Verify controlled PQ client cutover ({profile})"),
                (1, f"Verify controlled PQ client cutover ({profile})"),
                (0, f"Verify compiled discovery ({profile})"),
                (1, f"Verify compiled discovery ({profile})"),
                (0, f"Restore starter, reject stale sessions and verify private workflow recovery ({profile})"),
            ):
                page = deepcopy(self.page)
                job = page["jobs"][index]
                job["steps"] = [step for step in job["steps"] if step["name"] != label]
                with self.subTest(runner=job["name"], label=label), self.assertRaises(ValueError):
                    gate["verify"](SHA, self.source, 1, self.run, page)

    def test_older_restore_steps_are_insufficient(self):
        for profile in ("dev", "release"):
            for old in ("Restore starter and verify private workflow recovery",
                        "Restore authenticated starter and recover interrupted worker"):
                page = deepcopy(self.page)
                for step in page["jobs"][0]["steps"]:
                    if step["name"] == f"Restore starter, reject stale sessions and verify private workflow recovery ({profile})":
                        step["name"] = f"{old} ({profile})"
                with self.subTest(profile=profile, old=old), self.assertRaises(ValueError):
                    gate["verify"](SHA, self.source, 1, self.run, page)

    def test_linux_browser_and_installed_consumers_must_both_run(self):
        for profile in ("dev", "release"):
            for check in ("Native account browser", "Installed account and HTTP consumers"):
                label = f"{check} ({profile})"
                page = deepcopy(self.page)
                linux, mac = page["jobs"]
                linux["steps"] = [step for step in linux["steps"] if step["name"] != label]
                mac["steps"].append(dict(name=label, status="completed", conclusion="success"))
                with self.subTest(label=label), self.assertRaises(ValueError):
                    gate["verify"](SHA, self.source, 1, self.run, page)

    def test_mac_requires_verified_postgresql_linkage(self):
        mac = self.page["jobs"][1]
        label = "Verify macOS PostgreSQL binding linkage"
        mac["steps"] = [step for step in mac["steps"] if step["name"] != label]
        with self.assertRaises(ValueError):
            self.check()

    def test_linux_recovery_cannot_be_skipped_or_replaced_by_mac(self):
        for profile in ("dev", "release"):
            name = f"Restore starter, reject stale sessions and verify private workflow recovery ({profile})"
            page = deepcopy(self.page)
            linux, mac = page["jobs"]
            linux["steps"] = [step for step in linux["steps"] if step["name"] != name]
            linux["steps"].append(dict(name=name, status="completed", conclusion="skipped"))
            mac["steps"].append(dict(name=name, status="completed", conclusion="success"))
            with self.assertRaises(ValueError):
                gate["verify"](SHA, self.source, 1, self.run, page)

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
