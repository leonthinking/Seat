"""Check release inputs before any signing, network or disk-image operation."""
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "scripts/package-release.sh"


class PublicReleaseTests(unittest.TestCase):
    def test_ci_and_installed_player_checks_use_apple_silicon(self):
        workflows = ROOT / ".github/workflows"
        ci = (workflows / "ci.yml").read_text()
        release = (workflows / "release.yml").read_text()
        for workflow, jobs in ((ci, ("hosted-regression",)), (release, ("build", "playback"))):
            self.assertNotIn("macos-26-intel", workflow)
            for job in jobs:
                with self.subTest(job=job):
                    section = workflow.split(f"\n  {job}:\n", 1)[1].split("    steps:", 1)[0]
                    self.assertIn("    runs-on: macos-26\n", section)
        self.assertIn('assets/Seat-${RELEASE_TAG#v}-arm64.dmg', release)
        self.assertIn('scripts/bundle-media-libraries.py --verify-full-app "$app"', release)
        self.assertIn('scripts/test-release-decoder.py "$app"', release)
        for workflow in (ci, release):
            self.assertIn('scripts/mac-regression.py verify "$GITHUB_REPOSITORY" "$GITHUB_SHA"', workflow)

    def test_merge_candidates_use_a_read_only_verifier_from_their_base(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        triggers, jobs = ci.split("\njobs:\n", 1)
        pr = triggers.split("\n  pull_request:\n", 1)[1].split("\n  merge_group:", 1)[0]
        for event in ("opened", "reopened", "synchronize", "ready_for_review"):
            self.assertIn(event, pr)
        self.assertIn("checks_requested", triggers)
        self.assertIn("statuses: read", triggers)
        job = jobs.split("\n  physical-mac:\n", 1)[1]
        self.assertIn("!github.event.pull_request.draft", job)
        self.assertIn("github.event_name == 'merge_group'", job)
        self.assertIn('scripts/mac-regression.py verify "$GITHUB_REPOSITORY" "$GITHUB_SHA"', job)
        self.assertNotIn("self-hosted", job)
        self.assertNotIn("statuses: write", ci)
        self.assertIn("PR_BASE_SHA: ${{ github.event.pull_request.base.sha }}", job)
        self.assertIn("QUEUE_BASE_SHA: ${{ github.event.merge_group.base_sha }}", job)
        self.assertIn("ref: ${{ steps.verifier.outputs.ref }}", job)
        # Exercise the actual checkout decision offline. An empty ref would
        # cause checkout to run the candidate's verifier instead.
        select = textwrap.dedent(job.split("run: |\n", 1)[1].split("\n      - ", 1)[0])
        for event, base, expected in (("pull_request", "a" * 40, "a" * 40),
                                      ("merge_group", "b" * 40, "b" * 40),
                                      ("push", "", "c" * 40),
                                      ("pull_request", "", None), ("merge_group", "main", None)):
            with self.subTest(event=event, base=base), tempfile.TemporaryDirectory() as temp:
                output = Path(temp) / "output"
                env = {"GITHUB_EVENT_NAME": event, "GITHUB_SHA": "c" * 40, "GITHUB_OUTPUT": str(output),
                       "PR_BASE_SHA": base if event == "pull_request" else "",
                       "QUEUE_BASE_SHA": base if event == "merge_group" else ""}
                result = subprocess.run(["bash", "-ec", select], cwd=temp, env=env, capture_output=True)
                if expected:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(output.read_text().strip(), "ref=" + expected)
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(output.exists())

    def test_ci_triggers_and_release_chain_preserve_full_gates(self):
        workflows = ROOT / ".github/workflows"
        ci = (workflows / "ci.yml").read_text()
        release = (workflows / "release.yml").read_text()
        # Main pushes have their own evidence check. PRs, the merge queue,
        # manual runs and release tags enter full CI directly.
        triggers = ci.split("\njobs:\n", 1)[0]
        self.assertNotIn("\n  push:", triggers)
        self.assertNotIn("reuse-merge", ci + release)
        for event in ("pull_request", "merge_group", "workflow_dispatch", "workflow_call"):
            self.assertIn(f"\n  {event}:\n", triggers)
        self.assertNotIn("paths-ignore:", ci)
        self.assertIn("on:\n  push:\n    tags: ['v*']\n", release)
        self.assertIn("  test:\n    uses: ./.github/workflows/ci.yml", release)
        self.assertIn("  build:\n    needs: test", release)
        self.assertIn("  playback:\n    needs: build", release)
        self.assertIn("  publish:\n    needs: [build, playback]", release)
        physical = ci.split("  physical-mac:\n", 1)[1]
        self.assertIn("github.event_name == 'push' && (github.ref == 'refs/heads/main' || startsWith(github.ref, 'refs/tags/v'))", physical)
        self.assertIn('scripts/mac-regression.py verify "$GITHUB_REPOSITORY" "$GITHUB_SHA"', physical)
        self.assertIn('scripts/mac-regression.py verify "$GITHUB_REPOSITORY" "$GITHUB_SHA"', release)

    def test_only_verified_main_pushes_can_omit_the_second_run(self):
        workflows = ROOT / ".github/workflows"
        main = (workflows / "main.yml").read_text()
        ci = (workflows / "ci.yml").read_text()
        self.assertIn("Verify physical Mac ${{ github.ref }} at ${{ github.sha }}", ci)
        self.assertIn("on:\n  push:\n    branches: [main]\npermissions:", main)
        self.assertNotIn(": write", main)
        self.assertNotIn("continue-on-error", main)
        proof, fallback = main.split("\n  full-regression:\n")
        for permission in ("contents", "statuses", "actions", "pull-requests"):
            self.assertIn(permission + ": read", proof)
        self.assertIn("persist-credentials: false", proof)
        self.assertIn('scripts/mac-regression.py reuse-merge "$GITHUB_REPOSITORY" "$GITHUB_SHA"', proof)
        self.assertIn("reused: ${{ steps.proof.outputs.reused }}", proof)
        self.assertIn("needs: merge-evidence", fallback)
        self.assertIn("!cancelled() && (needs.merge-evidence.result != 'success' || "
                      "needs.merge-evidence.outputs.reused != 'true')", fallback)
        self.assertIn("uses: ./.github/workflows/ci.yml", fallback)

    def test_combined_mac_job_retains_both_lanes_in_order_and_isolation(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        combined = ci.split("  hosted-regression:\n", 1)[1].split("  system-player:\n", 1)[0]
        self.assertEqual(ci.count("runs-on: macos-26"), 1)
        self.assertEqual(combined.count("uses: actions/checkout@v4"), 2)
        self.assertEqual(combined.count("persist-credentials: false"), 2)
        self.assertIn("shell: bash", combined)
        self.assertNotIn("continue-on-error:", combined)
        self.assertNotIn("if:", combined)
        expected = (
            "path: system-lane",
            "working-directory: system-lane\n        run: ./scripts/build-app.sh release --public",
            "working-directory: system-lane\n        env:\n          SEATSIX_SYSTEM_PLAYER: '1'",
            "testBuildSelectsMatchingProfileAndEngineForAutomaticPlayback|testAutomaticSystemPlaybackNegotiatesHLSForMKVOnEmbyAndJellyfin|testCompatibilityRejectsMKVEvenWhenPathSaysMP4AndNeverOffersTranscode|SettingsViewTests",
            "working-directory: system-lane\n        run: python3 -m unittest discover -s tests -p 'test_public*.py' -v",
            "path: hosted-lane",
            "working-directory: hosted-lane\n        run: brew install mpv ffmpeg",
            "working-directory: hosted-lane\n        env:\n          SEATSIX_SYSTEM_PLAYER: '0'",
            r"SeatCoreTests\.|SeatProbeTests\.(FixtureName|LibraryCatalogProbe|PrivateReportWriter|SeriesPlaybackProbe|SubtitleSettingsProbe|TrackProbe|UserStateProbe)Tests|SeatAppTests\.(ApplicationModel|ApplicationStorage|PlaybackController|PlaybackWindowGeometry|PlaybackPreferences|ApplicationPreferences|SeriesPlaybackPreferences|ServerAddressForm|TrackLanguagePolicy)Tests",
            "python3 -m unittest discover -s tests -v",
            "python3 -m unittest discover -s scripts/integration -p 'test_*.py' -v",
        )
        cursor = 0
        for text in expected:
            with self.subTest(step=text):
                cursor = combined.index(text, cursor) + len(text)

    def test_system_player_compatibility_gate_propagates_all_results(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        gate = ci.split("  system-player:\n", 1)[1].split("  physical-mac:\n", 1)[0]
        self.assertIn("runs-on: ubuntu-latest", gate)
        self.assertIn("needs: hosted-regression", gate)
        self.assertIn("if: always()", gate)
        self.assertIn("HOSTED_RESULT: ${{ needs.hosted-regression.result }}", gate)
        command = gate.split("        run: ", 1)[1].strip()
        for result in ("success", "failure", "cancelled", "skipped", ""):
            with self.subTest(result=result):
                process = subprocess.run(["/bin/bash", "-e", "-c", command],
                                         env={**os.environ, "HOSTED_RESULT": result})
                self.assertEqual(process.returncode == 0, result == "success")

    def test_required_pr_result_rejects_skipped_missing_and_failed_jobs(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        summary = ci.split("\n  merge-result:\n", 1)[1]
        label = summary.split("    name:", 1)[1].splitlines()[0]
        for part in ("github.event_name == 'pull_request'", "!github.event.pull_request.draft",
                     "github.event_name == 'merge_group'", "&& 'pr-full-regression' ||"):
            self.assertIn(part, label)
        self.assertIn("always()", summary)
        command = textwrap.dedent(summary.split("        run: |\n", 1)[1])
        success = {"HOSTED": "success", "SYSTEM": "success", "PHYSICAL": "success"}
        subprocess.run(["bash", "-ec", command], env=success, check=True)
        for key, job in (("HOSTED", "hosted-regression"), ("SYSTEM", "system-player"), ("PHYSICAL", "physical-mac")):
            self.assertIn(key + ": ${{ needs." + job + ".result }}", summary)
            for result in ("skipped", "cancelled", "failure", ""):
                with self.subTest(job=job, result=result):
                    outcome = subprocess.run(["bash", "-ec", command], env={**success, key: result})
                    self.assertNotEqual(outcome.returncode, 0)

    def test_version_and_upgrade_guidance_are_current(self):
        subprocess.run([sys.executable, ROOT / "scripts/sync-version.py", "--check"], check=True)
        release_guide = (ROOT / "docs/releases.md").read_text()
        for required in ("⌘Q", "从 SeatSix 升级", "移除旧应用副本"):
            self.assertIn(required, release_guide)

    def test_readmes_keep_first_launch_and_checksum_help_collapsed(self):
        for file, heading, language, warning, verify in (
            ("README.md", "下载与安装", "zh-cn", "无法验证开发者", "校验下载的安装包"),
            ("README.en.md", "Download and install", "en-us", "verify the developer", "verify the installer"),
        ):
            with self.subTest(readme=file):
                body = (ROOT / file).read_text()
                self.assertNotRegex(body, r"(?i)SeatSix|\bIntel\b|-universal\.dmg|v0\.1\.2\b")
                install = body.split(f"## {heading}\n", 1)[1].split("\n## ", 1)[0]
                panels = re.findall(r"<details>\s*<summary>(.*?)</summary>(.*?)</details>", install, re.S)
                self.assertEqual(len(panels), 2)
                (first_title, first), (check_title, check) = panels
                self.assertIn(warning, first_title)
                self.assertIn(verify, check_title)
                for term in ("ad-hoc", "未经 Apple 公证" if language == "zh-cn" else "notarized by Apple",
                             f"https://support.apple.com/{language}/102445"):
                    self.assertIn(term, first)
                for term in (".dmg.sha256", "shasum -a 256 -c Seat*.dmg.sha256", "`OK`",
                             "请勿打开" if language == "zh-cn" else "don’t open"):
                    self.assertIn(term, check)
                visible = re.sub(r"<details>.*?</details>", "", install, flags=re.S)
                self.assertNotRegex(visible, r"(?i)<details|公证|校验|签名|ad-hoc|notari|sha256|checksum|verif")
                self.assertRegex(visible, r"Apple [Ss]ilicon")
                self.assertIn("macOS 14", visible)
                self.assertIn("https://github.com/leonthinking/Seat/releases/latest", visible)
                self.assertIn("-arm64.dmg", visible)
                self.assertEqual(re.findall(r"^(\d)\. ", visible, re.M), ["1", "2", "3"])

    def test_readmes_link_to_published_guides_screenshots_and_downloads(self):
        public = set((ROOT / "scripts/export-public-source.files").read_text().splitlines())
        for suffix, other in (("", ".en"), (".en", "")):
            readme = f"README{suffix}.md"
            guides = [f"docs/{page}{suffix}.md" for page in ("media-servers", "playback")]
            for page in [readme, *guides]:
                with self.subTest(page=page):
                    self.assertIn(page, public)
                    body = (ROOT / page).read_text()
                    links = re.findall(r'\]\(([^)]+)\)|(?:src|href)="([^"]+)"', body)
                    targets = {md or html for md, html in links}
                    for link in targets:
                        if link.startswith(("https://", "#")):
                            continue
                        path = ((ROOT / page).parent / link.split("#")[0]).resolve()
                        self.assertIn(path.relative_to(ROOT).as_posix(), public)
                        self.assertTrue(path.is_file(), link)
                    if page == readme:
                        for required in [f"README{other}.md", *guides, "LICENSE",
                                         "https://github.com/leonthinking/Seat/releases/latest",
                                         "https://seat-mac.vercel.app/en/" if suffix else "https://seat-mac.vercel.app/"]:
                            self.assertIn(required, targets)
                        for shot in ("home", "detail", "player"):
                            self.assertIn(f"docs/screenshots/{shot}.jpg", targets)

    def test_direct_play_and_transcoding_are_consistent_across_languages(self):
        for page in ("README.md", "README.en.md"):
            with self.subTest(page=page):
                rows = re.findall(r'^\| ([^|]+) \| (✓|—) \| (✓|—) \|$', (ROOT / page).read_text(), re.M)
                self.assertEqual(len(rows), 7)
                for server in ("Emby", "Jellyfin", "Plex", "飞牛私有云", "极空间影视", "绿联云", "KinoFlow"):
                    expected = "✓" if server in ("Emby", "Jellyfin") else "—"
                    self.assertEqual([(direct, transcode) for name, direct, transcode in rows if server in name],
                                     [("✓", expected)], server)

    def setUp(self):
        self.env = {k: v for k, v in os.environ.items()
                    if k not in {"SEATSIX_DEVELOPER_ID", "SEATSIX_NOTARY_PROFILE"}}

    def test_rejects_tag_other_than_bundle_version(self):
        for tag in ("v999.999.999", "../wrong", ""):
            with self.subTest(tag=tag):
                result = subprocess.run([PACKAGE, tag], env=self.env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn("Expected release tag", result.stderr)

    def test_partial_notarization_settings_cannot_fall_back_to_adhoc(self):
        with (ROOT / "scripts/Info.plist").open("rb") as source:
            version = plistlib.load(source)["CFBundleShortVersionString"]
        for variable in ("SEATSIX_DEVELOPER_ID", "SEATSIX_NOTARY_PROFILE"):
            with self.subTest(variable=variable):
                result = subprocess.run([PACKAGE, "v" + version], env={**self.env, variable: "example"},
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn("set both", result.stderr)

    def test_non_native_packaging_stops_before_staging_or_downloading(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            scripts = root / "scripts"
            scripts.mkdir()
            package = shutil.copy2(PACKAGE, scripts)
            shutil.copy2(ROOT / "scripts/Info.plist", scripts)
            uname = root / "uname"
            uname.write_text("#!/bin/sh\necho x86_64\n")
            uname.chmod(0o755)
            env = dict(self.env, PATH=str(root) + os.pathsep + self.env["PATH"])
            for args, settings, code, message in (
                    (["v999.999.999"], {}, 2, "Expected release tag"),
                    ([], {"SEATSIX_DEVELOPER_ID": "example"}, 2, "set both"),
                    ([], {}, 1, "Apple Silicon")):
                with self.subTest(message=message):
                    result = subprocess.run([package, *args], env={**env, **settings}, capture_output=True, text=True)
                    self.assertEqual(result.returncode, code)
                    self.assertIn(message, result.stderr)
                    self.assertFalse((root / "build").exists())


class AtomicReleaseTests(unittest.TestCase):
    name = "Seat-0.1.0-arm64.dmg"
    source = "Seat-0.1.0-decoder-sources.tar.gz"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.target = self.root / "v0.1.0"
        self.publisher = ROOT / "scripts/publish-release.py"

    def assets(self, directory, data, legacy=False, brand="Seat", version="0.1.0", arch="arm64"):
        directory.mkdir()
        dmg = f"{brand}-{version}-{arch}.dmg"
        payloads = {dmg: data}
        if not legacy:
            payloads[f"{brand}-{version}-decoder-sources.tar.gz"] = b"source for " + data
        for name, content in payloads.items():
            (directory / name).write_bytes(content)
            (directory / (name + ".sha256")).write_text(f"{hashlib.sha256(content).hexdigest()}  {name}\n")
        return directory

    def publish(self, candidate):
        return subprocess.run([sys.executable, self.publisher, candidate, self.target], capture_output=True)

    def test_atomic_initial_publish_and_replacement_exchange_complete_directories(self):
        first = self.assets(self.root / "first", b"first")
        second = self.assets(self.root / "second", b"second")
        second_inode = second.stat().st_ino
        self.publish(first).check_returncode()
        first_inode = self.target.stat().st_ino
        self.assertFalse(first.exists())
        self.publish(second).check_returncode()
        self.assertEqual(self.target.stat().st_ino, second_inode)
        self.assertEqual(second.stat().st_ino, first_inode)
        self.assertEqual((second / self.name).read_bytes(), b"first")
        self.assertEqual((self.target / self.name).read_bytes(), b"second")
        self.assertEqual((self.target / self.source).read_bytes(), b"source for second")

    def test_full_assets_upgrade_previous_local_format_and_require_source(self):
        previous_name = "Seat-0.1.0-universal.dmg"
        self.assets(self.target, b"system", legacy=True, arch="universal")
        missing = self.assets(self.root / "two", b"system", legacy=True)
        self.assertNotEqual(self.publish(missing).returncode, 0)
        self.assertEqual((self.target / previous_name).read_bytes(), b"system")
        candidate = self.assets(self.root / "full", b"full")
        self.publish(candidate).check_returncode()
        self.assertEqual((self.target / self.source).read_bytes(), b"source for full")
        self.assertEqual({p.name for p in candidate.iterdir()}, {previous_name, previous_name + ".sha256"})

    def test_universal_is_accepted_only_as_a_previous_local_release(self):
        previous = self.assets(self.target, b"previous", arch="universal")
        candidate = self.assets(self.root / "candidate", b"new", arch="universal")
        self.assertNotEqual(self.publish(candidate).returncode, 0)
        result = subprocess.run([sys.executable, self.publisher, "--check", previous, self.target.name],
                                capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        current = self.assets(self.root / "current", b"arm64")
        self.publish(current).check_returncode()
        self.assertEqual((self.target / self.name).read_bytes(), b"arm64")
        self.assertEqual((current / "Seat-0.1.0-universal.dmg").read_bytes(), b"previous")

    def test_incomplete_arm64_set_cannot_be_mistaken_for_a_legacy_installer(self):
        self.assets(self.target, b"partial", legacy=True)
        self.assertNotEqual(self.publish(self.assets(self.root / "new", b"full")).returncode, 0)
        self.assertEqual((self.target / self.name).read_bytes(), b"partial")

    def test_rebranding_upgrades_verified_seatsix_release_only_as_previous_local_set(self):
        previous_name = "SeatSix-0.1.0-universal.dmg"
        self.assets(self.target, b"previous", brand="SeatSix", arch="universal")
        legacy_candidate = self.assets(self.root / "legacy", b"bad", brand="SeatSix", arch="universal")
        self.assertNotEqual(self.publish(legacy_candidate).returncode, 0)
        bad = self.target / "SeatSix-0.1.0-decoder-sources.tar.gz.sha256"
        original = bad.read_bytes()
        bad.write_bytes(b"invalid")
        candidate = self.assets(self.root / "next", b"seat")
        self.assertNotEqual(self.publish(candidate).returncode, 0)
        self.assertEqual((self.target / previous_name).read_bytes(), b"previous")
        bad.write_bytes(original)
        self.publish(candidate).check_returncode()
        self.assertEqual((self.target / self.name).read_bytes(), b"seat")
        self.assertFalse((self.target / previous_name).exists())
        self.assertEqual((candidate / previous_name).read_bytes(), b"previous")

    def test_incomplete_candidate_mismatched_hash_and_user_files_keep_previous_release(self):
        self.assets(self.target, b"previous")
        incomplete = self.assets(self.root / "partial", b"incomplete")
        (incomplete / (self.name + ".sha256")).unlink()
        self.assertNotEqual(self.publish(incomplete).returncode, 0)
        mismatch = self.assets(self.root / "mismatch", b"bad")
        (mismatch / self.name).write_bytes(b"changed")
        self.assertNotEqual(self.publish(mismatch).returncode, 0)
        self.assertNotEqual(self.publish(self.assets(self.root / "empty", b"")).returncode, 0)
        corrupt_source = self.assets(self.root / "wrong-source", b"changed")
        (corrupt_source / self.source).write_bytes(b"other sources")
        self.assertNotEqual(self.publish(corrupt_source).returncode, 0)
        extra = self.target / "notes.txt"
        extra.write_text("keep")
        self.assertNotEqual(self.publish(self.assets(self.root / "good", b"new")).returncode, 0)
        self.assertEqual(extra.read_text(), "keep")
        self.assertEqual((self.target / self.name).read_bytes(), b"previous")

    def test_concurrent_packagers_use_their_own_signed_app_and_publish_matching_pair(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        for filename in ("Info.plist", "package-release.sh", "publish-release.py"):
            shutil.copy2(ROOT / "scripts" / filename, scripts)
        (scripts / "prepare-decoder.py").write_text("""
from pathlib import Path
import sys
Path(sys.argv[1]).mkdir(parents=True, exist_ok=True)
""")
        (scripts / "decoder-sources.py").write_text("""
import os, sys
from pathlib import Path
out = Path(sys.argv[1])
notices = out / "ThirdPartyNotices"
notices.mkdir(parents=True)
(notices / "LICENSE").write_text(os.environ["BUILD_LABEL"])
(out / "decoder-sources.tar.gz").write_text(os.environ["BUILD_LABEL"])
""")
        (scripts / "bundle-media-libraries.py").write_text("""
from pathlib import Path
import sys
assert sys.argv[1] == "--verify-full-app" and Path(sys.argv[2]).is_dir()
""")
        builder = scripts / "build-app.sh"
        builder.write_text("""#!/bin/bash
set -eu
[[ "$1" == "release" && "$2" == "--full" && -d "$SEATSIX_DECODER_PREFIX" ]]
[[ "$(cat "$SEATSIX_DECODER_NOTICES/LICENSE")" == "$BUILD_LABEL" ]]
app="$SEATSIX_PUBLIC_OUTPUT_DIR/Seat.app/Contents"
mkdir -p "$app"
cp scripts/Info.plist "$app/Info.plist"
echo "$BUILD_LABEL" > "$app/signature"
touch "$SYNC_DIR/$BUILD_LABEL"
""")
        builder.chmod(0o755)
        tools = self.root / "tools"
        tools.mkdir()
        for name in ("codesign", "spctl", "xcrun", "ditto"):
            tool = tools / name
            tool.write_text("#!/bin/sh\nexit 0\n")
            tool.chmod(0o755)
        # Pause both packagers between signing and imaging so sharing an app
        # path would let either invocation capture the other's signature.
        imaging = tools / "hdiutil"
        imaging.write_text(f"#!{sys.executable}\n" + """
import os, sys, time
from pathlib import Path
if sys.argv[1] == "create":
    deadline = time.monotonic() + 10
    while len(list(Path(os.environ["SYNC_DIR"]).iterdir())) != 2:
        if time.monotonic() > deadline:
            sys.exit(1)
        time.sleep(0.02)
    volume = Path(sys.argv[sys.argv.index("-srcfolder") + 1])
    assert sys.argv[sys.argv.index("-volname") + 1] == "Seat"
    assert {path.name for path in volume.iterdir()} == {"Seat.app", "Applications"}
    label = (volume / "Seat.app/Contents/signature").read_text()
    assert label.strip() == os.environ["BUILD_LABEL"]
    Path(sys.argv[-1]).write_text(label)
elif os.environ.get("IMAGE_VERIFY_FAILURE") == "1":
    sys.exit(1)
""")
        imaging.chmod(0o755)
        sync_dir = self.root / "ready"
        sync_dir.mkdir()
        env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"], SYNC_DIR=str(sync_dir),
                   SEATSIX_DECODER_PREFIX=str(self.root / "SDK"))
        env.pop("SEATSIX_DEVELOPER_ID", None)
        env.pop("SEATSIX_NOTARY_PROFILE", None)
        signed = dict(env, BUILD_LABEL="signed", SEATSIX_DEVELOPER_ID="A" * 40, SEATSIX_NOTARY_PROFILE="test")
        version = plistlib.loads((scripts / "Info.plist").read_bytes())["CFBundleShortVersionString"]
        published = self.root / "build/releases" / ("v" + version)
        published.parent.mkdir(parents=True)
        self.assets(published, b"previous", legacy=True, brand="SeatSix", version=version, arch="universal")
        runs = [subprocess.Popen([scripts / "package-release.sh"], cwd=self.root, env=environment,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                for environment in (signed, dict(env, BUILD_LABEL="adhoc"))]
        for process in runs:
            output, errors = process.communicate(timeout=20)
            self.assertEqual(process.returncode, 0, (output, errors))
        image = published / f"Seat-{version}-arm64.dmg"
        data = image.read_bytes()
        self.assertIn(data, (b"signed\n", b"adhoc\n"))
        self.assertEqual((published / (image.name + ".sha256")).read_text(),
                         f"{hashlib.sha256(data).hexdigest()}  {image.name}\n")
        source = published / f"Seat-{version}-decoder-sources.tar.gz"
        self.assertEqual(source.read_bytes(), data.strip())
        self.assertEqual((published / (source.name + ".sha256")).read_text(),
                         f"{hashlib.sha256(source.read_bytes()).hexdigest()}  {source.name}\n")
        failed = subprocess.run([scripts / "package-release.sh"], cwd=self.root,
                                env=dict(env, BUILD_LABEL="adhoc", IMAGE_VERIFY_FAILURE="1"),
                                capture_output=True, timeout=20)
        self.assertNotEqual(failed.returncode, 0)
        self.assertEqual(image.read_bytes(), data)
        self.assertEqual(source.read_bytes(), data.strip())
        self.assertEqual(list(published.parent.iterdir()), [published])
