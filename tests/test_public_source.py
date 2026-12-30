"""Regressions for publishing the public source without its private work history."""
import importlib.util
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
        names = (b"testSixtyFPSVideoRendersBeyondThirtyFPSAndFramesChange",
                 b"testShortFixtureSeekStillMeasuresDecodedAudioAndVideo",
                 b"testMKVHEVC10BitAndAC3ActuallyDecodeAndSeek",
                 b"testOutputMuteSurvivesTrackReplacementReloadAndRapidChanges")
        log = b"".join(b"Test Case '-[SeatPlaybackTests.Suite " + name + b"]' passed\n" for name in names)
        with self.assertRaisesRegex(ValueError, "libmpv"):
            mac_regression.validate_sdk_log(log)
        log += b"SEAT_RELEASE_SDK_VERIFIED\n"
        mac_regression.validate_sdk_log(log)
        for partial in [log.replace(name, b"other") for name in names] + [log + b"1 skipped"]:
            with self.assertRaises(ValueError):
                mac_regression.validate_sdk_log(partial)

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
                         ".github/workflows/release.yml", "scripts/package-release.sh",
                         "scripts/verify-installed-app.swift", "scripts/verify-libmpv.swift", "scripts/test-release-decoder.py",
                         "tests/fixtures/hevc-ac3.mkv", "docs/decoder-sources.md",
                         "scripts/decoder-sources.py", "scripts/decoder-sources.lock.json", "scripts/prepare-decoder.py"):
            self.assertIn(required, paths)
        # Adding compiled sources requires an explicit public-source review.
        compiled = {p.relative_to(ROOT).as_posix() for p in (ROOT / "Sources").rglob("*")
                    if p.suffix in (".swift", ".c", ".h")}
        self.assertFalse(compiled.difference(paths), compiled.difference(paths))


if __name__ == "__main__":
    unittest.main()
