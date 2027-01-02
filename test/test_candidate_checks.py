"""Exercise candidate CI evidence offline, including a partial job rerun."""
from copy import deepcopy
import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

gate = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/ci/candidate_checks.py"))
SHA = "a" * 40
DIGEST = "b" * 64


class NativeImages(unittest.TestCase):
    def step(self, profile, platform):
        digest = "a" if profile == "dev" else "b"
        hashes = " ".join(c*64 for c in (digest, "c", "d", "e", "f"))
        return (f'##[group]Run opam exec -- python3 -IB scripts/ci/native_images.py {profile} '
                '"$RUNNER_TEMP/framework-native.cdx.json"\n##[endgroup]\n'
                f'native-images-v1 {platform} {profile} {hashes}\n').encode()

    def test_same_libraries_required_in_each_job_across_profiles(self):
        for platform in ("darwin", "linux"):
            dev, release = [self.step(p, platform) for p in ("dev", "release")]
            verify = gate["verify_native_log"]
            data = verify(dev + release, platform)
            self.assertEqual(data["release"]["bin/framework-demo"], "b"*64)
            self.assertEqual(data["dev"]["libpq"], "e"*64)
            for change in (b"", release * 2, release.replace(platform.encode(), b"other"),
                           release.replace(b" release ", b" dev "),
                           release.replace(b"##[endgroup]\n", b"##[endgroup]\n##[group]Run other\n"),
                           *(release.replace(v*64, b"0"*64) for v in (b"c", b"d", b"e", b"f"))):
                with self.subTest(platform=platform), self.assertRaises(ValueError):
                    verify(dev + change, platform)


class RecoveryEvidence(unittest.TestCase):
    def setUp(self):
        self.counts = dict(fw_accounts=2, fw_owner_notes=2, fw_jobs=2, fw_native_items=2,
                           fw_native_receipts=1, effects=1, **{"framework_internal.framework_migrations": 4})
        self.record = dict(manifest=DIGEST, restored_counts=self.counts, denied_session_replays=3,
                           rejected_access_changes=31, rejected_account_changes=9, denied_disabled_logins=1,
                           final_receipts=2, final_effects=2,
                           restore_and_replay_seconds=28.5)

    def step(self, profile):
        cluster = "postgres (PostgreSQL) 15.20 — isolated test cluster"
        return [f"##[group]Run opam exec -- python3 -B test/job_scaffold/check_private.py --profile {profile}",
                "shell: /bin/bash", "##[endgroup]", cluster, cluster, json.dumps(self.record), cluster,
                "Two accounts, one accepted edit, one recovered receipt and revoked session checks passed.",
                cluster,
                "Physical recovery rejected the stale backup and recovered one acknowledged edit, receipt and logout from WAL.",
                cluster,
                "Private submission reconciled one deferred rejection and one lost acknowledgement with one job, effect and receipt.",
                "Worker restart after receipt commit settled one job in two attempts with one effect insert.",
                cluster,
                "Workflow edit retired the previous writer, verified a withheld form, denied unchanged POST "
                "and one last safe revision with receipt.",
                f"Installed {profile} scaffolder and generated application passed."]

    def verify(self, lines):
        log = "".join("2026-12-31T00:49:57.0920502Z " + line + "\r\n" for line in lines)
        return gate["verify_recovery_log"](log.encode(), "15.20")

    def test_both_profiles(self):
        data = self.verify(self.step("dev") + self.step("release"))
        expected = dict(self.record, private_submission=dict(deferred_rejections=1, lost_acknowledgements=1,
                                                             jobs=1, effects=1, receipts=1),
                        physical_recovery=dict(stale_backups_rejected=1, edits=1, receipts=1, logouts=1),
                        worker_restart=dict(attempts=2, effect_inserts=1, settled_jobs=1),
                        workflow_edit=dict(previous_writer_retired=True, withheld_forms=1,
                                           denied_unchanged_posts=1, receipts=1))
        self.assertEqual(data, {"dev": expected, "release": expected})

    def test_requires_reconciliation_and_workflow_edit_in_each_profile(self):
        for profile in ("dev", "release"):
            step = self.step(profile)
            other = self.step("release" if profile == "dev" else "dev")
            legacy = step.copy()
            legacy[-2] = legacy[-2].replace("retired the previous writer, ", "")
            with self.assertRaises(ValueError):
                self.verify(legacy + other)
            for fragment in ([], [step[-4], step[-4]], [step[-4].replace("one effect", "two effects")],
                             ["##[group]Run unrelated", "##[endgroup]", step[-4]]):
                with self.subTest(profile=profile, fragment=fragment), self.assertRaises(ValueError):
                    self.verify(step[:-4] + fragment + step[-3:] + other)
            for position in (-7, -5, -2):
                before, after = step[:position-1], step[position+1:]
                cluster, summary = step[position-1:position+1]
                for fragment in ([], [cluster], [summary], [cluster, summary, summary],
                                 [cluster.replace("15.20", "15.19"), summary],
                                 [cluster, summary.replace("one", "two")],
                                 [cluster, "##[group]Run unrelated", "##[endgroup]", summary]):
                    with self.subTest(profile=profile, position=position), self.assertRaises(ValueError):
                        self.verify(before + fragment + after + other)

    def test_missing_duplicate_or_later_step(self):
        dev, release = self.step("dev"), self.step("release")
        for lines in (dev, release, dev + dev + release, dev + release[:-1],
                      dev[:2] + ["##[group]Run different step"] + dev[2:] + release,
                      dev[:5] + ["##[group]Run other", "##[endgroup]"] + dev[5:] + release,
                      dev + release[:6] + release[5:], dev + release[:-1] + [dev[-1]],
                      dev + release[:4] + [release[4].replace("15.20", "15.19")] + release[5:]):
            with self.assertRaises(ValueError):
                self.verify(lines)

    def test_bad_summary(self):
        dev, release = self.step("dev"), self.step("release")
        legacy = dict(self.record)
        del legacy["rejected_account_changes"], legacy["denied_disabled_logins"]
        release[5] = json.dumps(legacy)
        with self.assertRaises(ValueError):
            self.verify(dev + release)
        for change in (dict(denied_session_replays=0), dict(rejected_access_changes=14),
                       dict(rejected_access_changes=30),
                       dict(rejected_account_changes=8), dict(denied_disabled_logins=0),
                       dict(manifest="c" * 64), dict(final_receipts=1), dict(final_effects=3),
                       dict(restore_and_replay_seconds=float("nan")), dict(restore_and_replay_seconds=-1),
                       dict(restored_counts={**self.counts, "effects": True}), dict(unexpected="private")):
            release[5] = json.dumps({**self.record, **change})
            with self.subTest(keys=list(change)), self.assertRaises(ValueError):
                self.verify(dev + release)
        for line in ('{"final_receipts": 0, ' + dev[5][1:], "{", "x" * 4097):
            release[5] = line
            with self.assertRaises(ValueError):
                self.verify(dev + release)


class AdmissionEvidence(unittest.TestCase):
    def step(self, profile):
        return [f"##[group]Run opam exec -- dune build -j 1 --profile {profile} --force "
                "@test/http_pq/qualification @test/http_pq/operator",
                "##[endgroup]", "Other transport checks passed.",
                "Controlled admission verified 14 peer helpers, peak 2, 3 reads and clean shutdown.",
                "Controlled client verified cutover, revocation, handler counts and restart with a retained floor.",
                "Controlled restore rejected stale state, denied 2 retired clients and served 1 recovery read.",
                "Controlled client verified two pinned generations, refused other peers before HTTP and bounded a stalled handshake."]

    def verify(self, lines):
        log = "".join("2027-01-01T00:00:00.0000000Z " + line + "\r\n" for line in lines)
        return gate["verify_admission_log"](log.encode())

    def test_both_profiles(self):
        record = dict(helpers=14, peak=2, reads=3,
                      restore=dict(stale_state_rejected=True, retired_clients_denied=2, recovery_reads=1))
        self.assertEqual(self.verify(self.step("dev") + self.step("release")), dict(dev=record, release=record))

    def test_requires_one_restore_in_each_profile(self):
        dev, release = self.step("dev"), self.step("release")
        report = dev[-2]
        for profile in (dev, release):
            for replacement in ([], [report, report], [report.replace("2 retired", "1 retired")],
                                [report.replace("1 recovery", "0 recovery")]):
                altered = profile[:-2] + replacement + profile[-1:]
                with self.subTest(profile=profile[0], replacement=replacement), self.assertRaises(ValueError):
                    self.verify(altered + release if profile is dev else dev + altered)
        with self.assertRaises(ValueError):
            self.verify(dev[:-2] + dev[-1:] + release + ["##[group]Run later", "##[endgroup]", report])

    def test_incomplete_or_conflicting_admission(self):
        dev, release = self.step("dev"), self.step("release")
        for lines in (dev, release, dev + dev + release, dev[:3] + dev[4:] + release,
                      dev[:2] + ["##[group]Run unrelated", "##[endgroup]"] + dev[2:] + release,
                      dev + release[:-1], dev + dev[3:] + release,
                      dev + release[:3] + ["##[group]Run later", "##[endgroup]"] + release[3:],
                      dev + release[:3] + [release[3].replace("peak 2", "peak 3")] + release[4:],
                      dev + [dev[3].replace("3 reads", "4 reads")] + release):
            with self.assertRaises(ValueError):
                self.verify(lines)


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


class RepeatInstall(unittest.TestCase):
    notices = {"DuneSprout-Apache-2.0.txt": "4"*64, "DuneSprout.md": "5"*64}
    log = "\n".join([
        '##[group]Run archive="$RUNNER_TEMP/framework.tar"', "##[endgroup]",
        SHA, "0"*64 + "  /runner/temp/framework.tar",
        '##[group]Run python3 -I scripts/ci/install_inventory.py summary "$RUNNER_TEMP/inventory"',
        "##[endgroup]", "linux-install-v3 " + " ".join(c*64 for c in "abadef"),
        "opam-audit-v1 121 " + "f"*64 + " " + "c"*64 + " " + "7"*40,
        "native-images-v1 linux installed " + " ".join(c*64 for c in "be123"),
        "starter-notices-v1 " + "4"*64 + " " + "5"*64, "",
    ]).encode()

    def setUp(self):
        self.run, self.page = record("pull-request.yml", [gate["INSTALL"]])
        self.run["id"] = 2
        self.job = self.page["jobs"][0]
        self.job.update(id=202, run_id=2)

    def compare(self, second=None, run_id=2):
        def api(path):
            return {"2": self.run, "2/jobs?filter=latest&per_page=100": self.page}[path]

        def job_log(job_id, limit):
            self.assertEqual(limit, 4)
            return {101: self.log, 202: self.log if second is None else second}[job_id]

        collect = gate["collect_installs"]
        with patch.dict(collect.__globals__, api=api, job_log=job_log):
            return collect(SHA, "0"*64, self.notices, dict(run_id=1, job_id=101), run_id)

    def test_single_run_has_no_repeat_evidence(self):
        self.assertEqual(self.compare(run_id=None), (gate["verify_inventory_log"](self.log, self.notices), {}))

    def test_records_distinct_job_and_both_advisory_snapshots(self):
        (_, audit, _), extra = self.compare(self.log.replace(b"7"*40, b"8"*40))
        repeat = extra["linux_install_repeat"]
        self.assertEqual((repeat["run_id"], repeat["job_id"], repeat["attempt"]), (2, 202, 1))
        self.assertEqual(audit["advisory_revision"], "7"*40)
        self.assertEqual(repeat["advisory_revision"], "8"*40)

    def test_no_reuse_or_substitution(self):
        for run_id in (0, 1, -1):
            with self.assertRaises(ValueError):
                self.compare(run_id=run_id)
        for target, change in ((self.job, dict(id=101)), (self.job, dict(steps=self.job["steps"][:-1])),
                               (self.run, dict(event="pull_request")), (self.run, dict(head_sha="d"*40)),
                               (self.job, dict(conclusion="failure"))):
            with patch.dict(target, change), self.assertRaises(ValueError):
                self.compare()

    def test_checks_archive_notices_packages_and_every_image(self):
        for old in [SHA, "121", *[c*64 for c in "abcdef012345"]]:
            with self.subTest(field=old), self.assertRaises(ValueError):
                self.compare(self.log.replace(old.encode(), b"9"*len(old), 1 if old == SHA else -1))

    def test_reports_changed_fields_without_printing_log_data(self):
        changed = self.log.replace(b"d"*64, b"9"*64).replace(b"3"*64, b"8"*64)
        with self.assertRaisesRegex(ValueError, "^clean Linux installations differ in installed.json, libargon2$"):
            self.compare(changed + b"private log line\n")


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
        for event in ("pull_request", "merge_group"):
            with self.subTest(event=event), self.assertRaises(ValueError):
                gate["verify"](SHA, self.source, 1, dict(self.run, event=event), self.page)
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

    def test_privacy_requires_the_exact_pushed_history_and_both_steps(self):
        workflow = "commit-email.yml"
        name = "GitHub no-reply emails"
        run, page = record(workflow, [name])
        run["event"] = "push"
        check = gate["verify"]
        self.assertEqual(check(SHA, workflow, 1, run, page)[name]["job_id"], 101)
        for event in ("pull_request", "merge_group", "workflow_dispatch"):
            with self.subTest(event=event), self.assertRaises(ValueError):
                check(SHA, workflow, 1, dict(run, event=event), page)
        for label in ("Check the submitted history without displaying addresses",
                      "Exercise local hooks in disposable repositories"):
            changed = deepcopy(page)
            steps = changed["jobs"][0]["steps"]
            original = next(step for step in steps if step["name"] == label)
            steps.remove(original)
            for replacement in ([], [original, original], [dict(original, conclusion="skipped")]):
                with self.subTest(label=label, replacement=replacement), self.assertRaises(ValueError):
                    changed["jobs"][0]["steps"] = steps + replacement
                    check(SHA, workflow, 1, run, changed)
        page["jobs"][0]["head_sha"] = "b"*40
        with self.assertRaises(ValueError):
            check(SHA, workflow, 1, run, page)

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

    def test_cutover_alone_cannot_qualify_bounded_admission(self):
        for profile in ("dev", "release"):
            for index in (0, 1):
                page = deepcopy(self.page)
                job = page["jobs"][index]
                for step in job["steps"]:
                    if step["name"] == f"Verify controlled PQ client cutover and bounded admission ({profile})":
                        step["name"] = f"Verify controlled PQ client cutover ({profile})"
                with self.subTest(profile=profile, runner=job["name"]), self.assertRaises(ValueError):
                    gate["verify"](SHA, self.source, 1, self.run, page)

    def test_older_matrix_without_cutover_or_restore_is_insufficient(self):
        for profile in ("dev", "release"):
            for index, label in (
                (0, f"Verify controlled PQ client cutover and bounded admission ({profile})"),
                (1, f"Verify controlled PQ client cutover and bounded admission ({profile})"),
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

    def test_account_only_browser_evidence_cannot_qualify_note_forms(self):
        for profile in ("dev", "release"):
            page = deepcopy(self.page)
            for step in page["jobs"][0]["steps"]:
                if step["name"] == f"Native account browser and installed note forms ({profile})":
                    step["name"] = f"Native account browser ({profile})"
            with self.subTest(profile=profile), self.assertRaises(ValueError):
                gate["verify"](SHA, self.source, 1, self.run, page)

    def test_linux_browser_and_installed_consumers_must_both_run(self):
        for profile in ("dev", "release"):
            for check in ("Native account browser and installed note forms", "Installed account and HTTP consumers"):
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

    def test_requires_final_demo_linkage_in_both_profiles_on_each_platform(self):
        for job in self.page["jobs"]:
            for profile in ("dev", "release"):
                label = f"Verify final demo native images ({profile})"
                with self.subTest(job=job["name"], profile=profile):
                    with self.assertRaises(ValueError):
                        page = deepcopy(self.page)
                        current = next(j for j in page["jobs"] if j["name"] == job["name"])
                        current["steps"] = [step for step in current["steps"] if step["name"] != label]
                        gate["verify"](SHA, self.source, 1, self.run, page)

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
