"""Regressions for publishing the public source without its private work history."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("public_source", ROOT / "scripts/export-public-source.py")
public_source = importlib.util.module_from_spec(spec)
spec.loader.exec_module(public_source)
mac_spec = importlib.util.spec_from_file_location("mac_regression", ROOT / "scripts/mac-regression.py")
mac_regression = importlib.util.module_from_spec(mac_spec)
mac_spec.loader.exec_module(mac_regression)


class PhysicalMacRegressionTests(unittest.TestCase):
    sdk_cases = (b"testSixtyFPSVideoRendersBeyondThirtyFPSAndFramesChange",
                 b"testShortFixtureSeekStillMeasuresDecodedAudioAndVideo",
                 b"testMKVHEVC10BitAndAC3ActuallyDecodeAndSeek",
                 b"testOutputMuteSurvivesTrackReplacementReloadAndRapidChanges")

    def test_filter_with_no_match_or_partial_results_cannot_pass(self):
        manifest = "SeatAppTests.Example/testOne\nSeatAppTests.Example/testTwo\n"
        output = b"Test Case '-[SeatAppTests.Example testOne]' passed (0.02 seconds).\n"
        with mock.patch.object(mac_regression.subprocess, "check_output", return_value=manifest):
            self.assertEqual(mac_regression.check_swift(output, {"SeatAppTests.Example/testOne"}, {}), 1)
            for selector in ("SeatAppTests.Example/testMissing", "SeatAppTests.Example/", "SeatAppTests.", ""):
                with self.subTest(selector=selector), self.assertRaises(ValueError):
                    mac_regression.check_swift(output, {selector} if selector else (), {})

    def test_report_rejects_non_native_hosts_before_git_or_github(self):
        for system, machine in (("Darwin", "x86_64"), ("Linux", "arm64")):
            with self.subTest(system=system, machine=machine), \
                    mock.patch.object(mac_regression.platform, "system", return_value=system), \
                    mock.patch.object(mac_regression.platform, "machine", return_value=machine), \
                    mock.patch.object(mac_regression, "output") as command, \
                    mock.patch.object(mac_regression, "record_run") as record:
                with self.assertRaisesRegex(SystemExit, "Apple Silicon"):
                    mac_regression.report("owner/Seat", "a" * 40)
                command.assert_not_called()
                record.assert_not_called()

    def test_verify_can_read_owner_status_on_linux(self):
        passed = {"state": "success", "context": mac_regression.CONTEXT, "creator": {"login": "owner"},
                  "description": "Full regression passed; log SHA-256 " + "a" * 64}
        with mock.patch.object(mac_regression.platform, "system", return_value="Linux"), \
                mock.patch.object(mac_regression.platform, "machine", return_value="x86_64"), \
                mock.patch.object(mac_regression, "statuses_for", return_value=[passed]) as statuses, \
                mock.patch.object(mac_regression.time, "sleep", side_effect=AssertionError), \
                mock.patch("builtins.print"):
            mac_regression.verify("owner/Seat", "b" * 40)
            statuses.assert_called_once_with("owner/Seat", "b" * 40)

    def test_missing_candidate_status_never_falls_back_to_a_previous_commit(self):
        candidate = "c" * 40
        with mock.patch.object(mac_regression, "output", return_value="[]") as request, \
                mock.patch.object(mac_regression.time, "sleep"):
            with self.assertRaisesRegex(SystemExit, candidate):
                mac_regression.verify("owner/Seat", candidate)
        self.assertTrue(request.called)
        for call in request.call_args_list:
            self.assertEqual(call.args[:2], ("gh", "api"))
            self.assertEqual(call.args[2].split("?")[0], f"repos/owner/Seat/commits/{candidate}/statuses")

    def test_local_and_release_runs_ignore_inherited_player_overrides(self):
        keys = ("SEATSIX_SYSTEM_PLAYER", "SEATSIX_DECODER_PREFIX", "SEAT_EXPECTED_SDK")
        with mock.patch.dict("os.environ", dict.fromkeys(keys, "1")):
            self.assertFalse(set(keys).intersection(mac_regression.playback_environment()))
            release = mac_regression.playback_environment(Path("/tmp/sdk"))
            self.assertNotIn(keys[0], release)
            self.assertEqual([release[k] for k in keys[1:]], ["/tmp/sdk", "/tmp/sdk"])

    def test_sdk_requires_startup_decode_seek_and_mute(self):
        names = self.sdk_cases
        log = b"".join(b"Test Case '-[SeatPlaybackTests.Suite " + name + b"]' passed\n" for name in names)
        with self.assertRaisesRegex(ValueError, "libmpv"):
            mac_regression.validate_sdk_log(log)
        log += b"SEAT_RELEASE_SDK_VERIFIED\n"
        mac_regression.validate_sdk_log(log)
        for partial in [log.replace(name, b"other") for name in names] + [log + b"1 skipped"]:
            with self.assertRaises(ValueError):
                mac_regression.validate_sdk_log(partial)

    def test_proof_header_identifies_the_commit_without_disclosing_environment_values(self):
        commit = "a" * 40
        with tempfile.TemporaryDirectory() as folder:
            library = Path(folder) / "opt/mpv/lib/libmpv.dylib"
            library.parent.mkdir(parents=True)
            library.touch()
            env = {"GH_TOKEN": "private-fixture-token", "DEVELOPER_DIR": "/private/fixture-xcode",
                   "HOMEBREW_PREFIX": folder}
            with mock.patch.dict("os.environ", env), \
                    mock.patch.object(mac_regression.shutil, "which", return_value=str(library)), \
                    mock.patch.object(mac_regression, "output", return_value="private-fixture-session") as output:
                header = mac_regression.proof_header(commit)
                self.assertRegex(header, rb"\ASEAT_FULL_V1 " + commit.encode() + rb" [0-9a-f]{64}\n\Z")
                self.assertEqual(header, mac_regression.proof_header(commit))
                # The media-reference control launches mpv separately from libmpv.
                with mock.patch.object(mac_regression.shutil, "which",
                                       side_effect=lambda name: None if name == "mpv" else str(library)):
                    self.assertEqual(mac_regression.proof_header(commit), b"")
                output.return_value = "different-fixture-session"
                self.assertNotEqual(header, mac_regression.proof_header(commit))
                output.side_effect = OSError("unavailable")
                self.assertEqual(mac_regression.proof_header(commit), b"")

    def exercise_proof(self, fault=None):
        commit = "a" * 40
        header = b"SEAT_FULL_V1 " + commit.encode() + b" " + b"b" * 64 + b"\n"
        case = "SeatPlaybackTests.MediaAdjustmentTests/testDisplayRatioFollowsDecodedPixelAspectRotationAndReplacedMedia"
        ordinary = (f"Test Case '-[{case.replace('/', ' ')}]' passed\nExecuted 1 test, with 0 failures\n".encode()
                    + b"Ran 1 test in 0.1s\nOK\n" * 2)
        prepare = b"decoder prepared \xff\r\n"
        sdk = b"".join(b"Test Case '-[SeatPlaybackTests.Suite " + name + b"]' passed\n" for name in self.sdk_cases)
        marker = b"SEAT_RELEASE_SDK_VERIFIED\n"
        if fault == "misplaced marker":
            prepare += marker
        else:
            sdk += marker
        stages = []

        def run(command, **kwargs):
            if command[0] == "git":
                return subprocess.CompletedProcess(command, 0)
            if command == ["./scripts/test.sh"]:
                phase, log = "ordinary", ordinary
            elif "scripts/prepare-decoder.py" in command:
                phase, log = "prepare", prepare
            else:
                self.assertEqual(command[:2], ["swift", "test"])
                self.assertTrue(kwargs["env"]["SEAT_EXPECTED_SDK"])
                phase, log = "sdk", sdk
            stages.append(phase)
            return subprocess.CompletedProcess(command, 1 if fault == phase else 0, stdout=log)

        def read(command, **kwargs):
            if command[0] == "swift" and "list" in command:
                return case + "\n"
            self.assertEqual(command[0], "git")
            return commit if "rev-parse" in command else b""

        with io.TextIOWrapper(io.BytesIO(), write_through=True) as stream, \
                mock.patch.object(mac_regression.sys, "stdout", stream), \
                mock.patch.object(mac_regression, "proof_header", return_value=header) as make_header, \
                mock.patch.object(subprocess, "run", side_effect=run), \
                mock.patch.object(subprocess, "check_output", side_effect=read):
            digest = mac_regression.run_suite(commit)
            make_header.assert_called_with(commit)
            self.assertEqual(stages, ["ordinary", "prepare", "sdk"])
            expected = header + ordinary + mac_regression.SDK_BOUNDARY + prepare + sdk
            self.assertEqual(stream.buffer.getvalue(), expected)
            self.assertEqual(expected.count(mac_regression.SDK_BOUNDARY), 1)
            self.assertEqual(digest, hashlib.sha256(expected).hexdigest())

    def test_report_hash_covers_exact_stdout_with_separate_full_and_sdk_runs(self):
        self.exercise_proof()

    def test_failed_commands_or_misplaced_sdk_marker_cannot_produce_a_report(self):
        for stage in ("ordinary", "prepare", "sdk"):
            with self.subTest(stage=stage), self.assertRaises(subprocess.CalledProcessError):
                self.exercise_proof(stage)
        with self.assertRaises(ValueError):
            self.exercise_proof("misplaced marker")

    def test_retest_invalidates_previous_pass_and_cannot_overwrite_newer_failure(self):
        with mock.patch.object(mac_regression, "post_status", return_value="12") as post, \
                mock.patch.object(mac_regression, "run_suite", side_effect=ValueError) as run, \
                mock.patch.object(mac_regression, "statuses_for") as statuses:
            statuses.return_value = [{"context": mac_regression.CONTEXT, "creator": {"login": "owner"}, "id": 12}]
            with self.assertRaises(ValueError):
                mac_regression.record_run("owner/Seat", "a" * 40)
            self.assertEqual([c.args[2] for c in post.call_args_list], ["pending", "failure"])
            statuses.return_value[0]["id"] = 13
            with self.assertRaises(ValueError):
                mac_regression.record_run("owner/Seat", "a" * 40)
            self.assertEqual(post.call_args.args[2], "pending")
            run.side_effect = None
            run.return_value = "b" * 64
            with self.assertRaises(SystemExit):
                mac_regression.record_run("owner/Seat", "a" * 40)
            self.assertEqual(post.call_args.args[2], "pending")
            statuses.return_value[0]["id"] = 12
            mac_regression.record_run("owner/Seat", "a" * 40)
            self.assertEqual(post.call_args.args[2], "success")

    def test_only_latest_owner_result_with_log_digest_can_pass(self):
        passed = {"state": "success", "context": mac_regression.CONTEXT, "creator": {"login": "owner"},
                  "description": "Full regression passed; log SHA-256 " + "a" * 64}
        self.assertTrue(mac_regression.verified_status([passed], "owner"))
        self.assertFalse(mac_regression.verified_status([], "owner"))
        self.assertFalse(mac_regression.verified_status([passed], "someone-else"))
        self.assertFalse(mac_regression.verified_status([dict(passed, context="other")], "owner"))
        for update in ({"state": "failure"}, {"state": "pending"}, {"description": ""}):
            self.assertFalse(mac_regression.verified_status([dict(passed, **update), passed], "owner"))

    def test_incomplete_or_skipped_regressions_cannot_pass(self):
        swift = b"Executed 866 tests, with 0 failures (0 unexpected)\n"
        python = b"Ran 12 tests in 1s\nOK\n"
        playback = b"Test Case '-[SeatPlaybackTests.MediaAdjustmentTests testDisplayRatioFollowsDecodedPixelAspectRotationAndReplacedMedia]' passed\n"
        complete = playback + swift + python * 2
        mac_regression.validate_log(complete + "ℹ skipped 0\nℹ todo 0\n# skipped 0\n# todo 0\n".encode())
        for log in (swift + python * 2, playback + swift + python, playback + python * 2):
            with self.assertRaises(ValueError):
                mac_regression.validate_log(log)
        for line in ("1 test skipped", "OK (skipped=1)", "test_example ... skipped 'unavailable'",
                     "Test Case '-[ExampleTests testExample]' skipped (0.001 seconds).",
                     "ℹ skipped 1", "ℹ todo 2", "# skipped 1", "# todo 10"):
            with self.subTest(line=line), self.assertRaisesRegex(ValueError, "skipped"):
                mac_regression.validate_log(complete + line.encode() + b"\n")


class MergedRegressionTests(unittest.TestCase):
    repository = "owner/Seat"
    base, head, candidate, final, tree = (char * 40 for char in "abcde")
    digest = "f" * 64
    source_status = f"commits/{candidate}/statuses?per_page=100"
    target_status = f"commits/{final}/statuses?per_page=100"

    def setUp(self):
        def commit(sha):
            return {"sha": sha, "tree": {"sha": self.tree}, "parents": [{"sha": self.base}, {"sha": self.head}]}

        repo = {"full_name": self.repository}
        self.push = {"ref": "refs/heads/main", "before": self.base, "after": self.final,
                     "forced": False, "repository": repo}
        self.pr = {"state": "closed", "number": 37, "merged_at": "2026-01-01T12:10:00Z",
                   "merge_commit_sha": self.final, "head": {"sha": self.head},
                   "base": {"sha": self.base, "ref": "main", "repo": repo}}
        passed = {"status": "completed", "conclusion": "success"}
        self.run = dict(passed, id=8402, run_number=17, run_attempt=2, path=".github/workflows/ci.yml",
                        updated_at="2026-01-01T12:09:01Z",
                        head_sha=self.head, event="pull_request", repository=repo)
        self.history = {"workflow_runs": [self.run], "total_count": 1}
        # A rerun of failed jobs keeps earlier successes from the same workflow run.
        self.jobs = {name: dict(passed, name=name, run_id=8402, head_sha=self.head, steps=[],
                                completed_at="2026-01-01T12:00:00Z")
                     for name in ("hosted-regression", "system-player", "physical-mac", "pr-full-regression")}
        self.step = dict(passed, name=f"Verify physical Mac refs/pull/37/merge at {self.candidate}")
        self.jobs["physical-mac"].update(steps=[self.step], completed_at="2026-01-01T12:08:00Z")
        self.jobs["pr-full-regression"]["completed_at"] = "2026-01-01T12:09:00Z"
        self.owner = {"context": mac_regression.CONTEXT, "creator": {"login": "owner"}, "state": "success",
                      "created_at": "2026-01-01T12:07:00Z",
                      "description": "Full regression passed; log SHA-256 " + self.digest}
        self.api = {
            f"git/commits/{self.final}": commit(self.final),
            f"commits/{self.final}/pulls": [self.pr],
            f"actions/workflows/ci.yml/runs?head_sha={self.head}&event=pull_request&per_page=100": self.history,
            "actions/runs/8402/jobs?filter=latest&per_page=100": {"jobs": list(self.jobs.values()), "total_count": 4},
            f"git/commits/{self.candidate}": commit(self.candidate),
            self.source_status: [self.owner], self.target_status: [],
        }

    def check_reuse(self, expected=False, **overrides):
        with tempfile.TemporaryDirectory() as folder:
            event, output, summary = (Path(folder) / name for name in ("event", "output", "summary"))
            event.write_text(json.dumps(self.push))
            output.touch()
            summary.touch()
            env = {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "GITHUB_RUN_ATTEMPT": "1",
                   "GITHUB_EVENT_PATH": str(event), "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary)}
            replies = {f"repos/{self.repository}/{path}": value for path, value in self.api.items()}

            def read(tool, action, endpoint):
                self.assertEqual((tool, action), ("gh", "api"))
                self.assertIn(endpoint, replies)
                if replies[endpoint] is None:
                    raise subprocess.CalledProcessError(1, [tool, action, endpoint])
                return json.dumps(replies[endpoint])

            with mock.patch.dict("os.environ", {**env, **overrides}, clear=True), mock.patch("sys.stdout"), \
                    mock.patch.object(mac_regression, "output", side_effect=read) as api:
                mac_regression.reuse_merge(self.repository, self.final)
            self.assertEqual("reused=true" in output.read_text().splitlines(), expected)
            if expected:
                self.assertEqual({call.args[-1] for call in api.call_args_list}, replies.keys())
                receipt = summary.read_text()
                for field in ("#37", self.candidate, self.final, self.tree, "8402", self.digest):
                    self.assertIn(field, receipt)

    def test_same_merge_tree_reuses_a_successful_pr_and_records_the_source(self):
        self.check_reuse(expected=True)
        earlier = dict(self.run, id=8401, run_number=16, updated_at="2026-01-01T11:00:00Z", conclusion="failure")
        self.history.update(workflow_runs=[earlier, self.run], total_count=2)
        self.check_reuse(expected=True)
        earlier["updated_at"] = "2026-01-01T12:09:30Z"
        self.check_reuse()

    def test_only_the_first_regular_main_push_can_reuse(self):
        for env in ({"GITHUB_EVENT_NAME": "pull_request"}, {"GITHUB_REF": "refs/tags/v1.0.0"},
                    {"GITHUB_RUN_ATTEMPT": "2"}):
            with self.subTest(env=env):
                self.check_reuse(**env)
        for change in ({"forced": True}, {"before": self.head}, {"after": self.candidate}):
            with self.subTest(change=change), mock.patch.dict(self.push, change):
                self.check_reuse()

    def test_changed_merge_or_stale_pr_checks_require_fresh_regression(self):
        source = self.api[f"git/commits/{self.candidate}"]
        target = self.api[f"git/commits/{self.final}"]
        for label, record, change in (
            ("tree", source, {"tree": {"sha": "0" * 40}}),
            ("reversed parents", source, {"parents": source["parents"][::-1]}),
            ("squash", target, {"parents": target["parents"][:1]}),
            ("different merge", self.pr, {"merge_commit_sha": self.candidate}),
            ("other workflow", self.run, {"path": ".github/workflows/other.yml"}),
            ("incomplete history", self.history, {"total_count": 101}),
            ("failed run", self.run, {"conclusion": "failure"}),
            ("failed summary", self.jobs["pr-full-regression"], {"conclusion": "failure"}),
            ("after merge", self.jobs["physical-mac"], {"completed_at": "2026-01-01T12:11:00Z"}),
            ("different run", self.jobs["system-player"], {"run_id": 8401}),
            ("skipped job", self.jobs["hosted-regression"], {"conclusion": "skipped"}),
            ("wrong PR", self.step, {"name": f"Verify physical Mac refs/pull/38/merge at {self.candidate}"}),
            ("failed step", self.step, {"conclusion": "failure"}),
        ):
            with self.subTest(label=label), mock.patch.dict(record, change):
                self.check_reuse()

    def test_missing_or_superseded_reports_prevent_reuse(self):
        for key, reports in (
            (self.source_status, []),
            (self.source_status, [dict(self.owner, creator={"login": "other"})]),
            (self.source_status, [dict(self.owner, state="pending"), self.owner]),
            (self.source_status, [dict(self.owner, created_at="2026-01-01T12:09:00Z")]),
            (self.target_status, [dict(self.owner, state="failure")]),
            (self.target_status, None),
        ):
            with self.subTest(key=key, reports=reports), mock.patch.dict(self.api, {key: reports}):
                self.check_reuse()


class PublicSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name) / "development"
        self.repo.mkdir()
        self.destination = Path(temp.name) / "public"
        self.git("init", "-q")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "user.name", "Fixture")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.filemode", "true")
        (self.repo / "scripts").mkdir()
        self.manifest = self.repo / public_source.MANIFEST
        self.manifest.write_text("app.swift\nscripts/build.sh\n")
        (self.repo / "app.swift").write_text("public code\n")
        (self.repo / "scripts/build.sh").write_text("#!/bin/sh\n")
        (self.repo / "scripts/build.sh").chmod(0o755)
        (self.repo / "record.txt").write_text("synthetic private history\n")
        self.commit()

    def git(self, *arguments):
        subprocess.run(["git", "-C", str(self.repo), *arguments], capture_output=True, check=True)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture")

    def test_export_only_contains_reviewed_blobs_from_selected_commit(self):
        (self.repo / "app.swift").write_text("updated code\n")
        (self.repo / "record.txt").unlink()
        self.commit()
        (self.repo / "app.swift").write_text("uncommitted edits\n")
        self.manifest.write_text("record.txt\n")
        (self.repo / "secret.txt").write_text("untracked fixture\n")
        self.assertEqual(public_source.export(self.repo, self.destination, "HEAD~1"), 2)
        self.assertEqual({p.relative_to(self.destination).as_posix() for p in self.destination.rglob("*")},
                         {"app.swift", "scripts", "scripts/build.sh"})
        self.assertEqual((self.destination / "app.swift").read_text(), "public code\n")
        self.assertEqual((self.destination / "scripts/build.sh").stat().st_mode & 0o777, 0o755)

    def test_export_rejects_existing_destination_without_writing(self):
        self.destination.mkdir()
        marker = self.destination / "keep"
        marker.write_text("preserve")
        with self.assertRaises(FileExistsError):
            public_source.export(self.repo, self.destination)
        self.assertEqual(list(self.destination.iterdir()), [marker])
        self.assertEqual(marker.read_text(), "preserve")

    def test_missing_paths_directories_and_links_fail_closed(self):
        (self.repo / "alias").symlink_to("record.txt")
        for name in ("missing", "alias", "scripts", "../outside", ".git/config"):
            with self.subTest(name=name):
                self.manifest.write_text("app.swift\n" + name + "\n")
                self.commit()
                with self.assertRaises(ValueError):
                    public_source.export(self.repo, self.destination)
                self.assertFalse(self.destination.exists())

    def test_public_manifest_contains_required_inputs_and_no_private_materials(self):
        paths = (ROOT / public_source.MANIFEST).read_text().splitlines()
        for name in paths:
            with self.subTest(name=name):
                self.assertTrue((ROOT / name).is_file(), name)
                self.assertNotIn(name.split("/")[0], {".git", ".runtime", "build", "work", "outputs", "prototype"})
                self.assertFalse(name.startswith(("docs/native-verification/", "docs/prototype-previews/")))
        for required in ("README.md", "LICENSE", "Package.swift", "scripts/build-app.sh",
                         "icon/Seat.png", "Sources/SeatApp/Resources/SeatMark.png",
                         "scripts/build-app-colors.sh", "icon/Seat.xcassets/Contents.json",
                         "icon/Seat.xcassets/SeatAccent.colorset/Contents.json",
                         "Sources/SeatApp/BrowseSearchField.swift",
                         "scripts/test.sh", "scripts/mac-regression.py", ".github/workflows/ci.yml",
                         ".github/workflows/main.yml", ".github/workflows/release.yml", "scripts/package-release.sh",
                         "scripts/verify-installed-app.swift", "scripts/verify-libmpv.swift", "scripts/test-release-decoder.py",
                         "tests/fixtures/hevc-ac3.mkv", "docs/decoder-sources.md",
                         "scripts/decoder-sources.py", "scripts/decoder-sources.lock.json", "scripts/prepare-decoder.py"):
            self.assertIn(required, paths)
        # The product, its Swift tests and their fixtures travel together.
        # Development-only lab tests belong to a separate target.
        common = [ROOT / "Sources", ROOT / "tests/fixtures"]
        common.extend(d for d in (ROOT / "tests").glob("*Tests") if d.name != "SeatLabTests")
        required = {p.relative_to(ROOT).as_posix() for directory in common
                    for p in directory.rglob("*") if p.is_file() and p.name != ".DS_Store"}
        self.assertFalse(required.difference(paths), required.difference(paths))


if __name__ == "__main__":
    unittest.main()
