"""Build orchestration tests with fake Swift and signing, never a real build."""

import hashlib
import json
import os
import plistlib
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import struct
import time
import unittest
from unittest import mock


BUILD_SCRIPT = Path(__file__).resolve().parents[1] / "scripts/build-app.sh"


class AppBuildTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "scripts").mkdir()
        (self.root / "docs").mkdir()
        (self.root / "tools").mkdir()
        shutil.copyfile(BUILD_SCRIPT, self.root / "scripts/build-app.sh")
        shutil.copyfile(BUILD_SCRIPT.with_name("build-app-colors.sh"), self.root / "scripts/build-app-colors.sh")
        shutil.copyfile(BUILD_SCRIPT.with_name("Info.plist"), self.root / "scripts/Info.plist")
        shutil.copyfile(BUILD_SCRIPT.with_name("publish-app.py"), self.root / "scripts/publish-app.py")
        (self.root / "scripts/build-icon.sh").write_text('cp "$1" "$3"\n')
        (self.root / "icon").mkdir()
        (self.root / "icon/Seat.png").write_bytes(b"icon-stub")
        shutil.copytree(BUILD_SCRIPT.parents[1] / "icon/Seat.xcassets", self.root / "icon/Seat.xcassets")
        (self.root / "docs/third-party-media.md").write_text("test notice")
        (self.root / "docs/Silero-VAD-LICENSE").write_text("Silero MIT")
        (self.root / "LICENSE").write_text("test license")
        self.app = self.root / "build/Seat.app"
        (self.app / "Contents/MacOS").mkdir(parents=True)
        shutil.copyfile(self.root / "scripts/Info.plist", self.app / "Contents/Info.plist")
        (self.app / "Contents/MacOS/Seat").write_text("old")
        self.legacy = self.root / "build/Theater.app"
        self.previous_brand = self.root / "build/SeatSix.app"
        (self.app / "original-marker").write_text("preserve on failure")
        self.log = self.root / "events.log"
        self.gate = self.root / "allow-first-sign"
        self.processes = []
        self.addCleanup(self.stop_processes)
        self.make_tools()

    def stop_processes(self):
        # Release test stubs before terminating the top-level build processes.
        self.gate.touch()
        for process in self.processes:
            if process.poll() is None:
                process.terminate()
            try:
                process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate(timeout=5)

    def make_tools(self):
        common = '''import os, sys, time
from pathlib import Path
root = Path(os.environ["SEATSIX_TEST_ROOT"])
build_id = os.environ["SEATSIX_TEST_BUILD_ID"]
def event(message):
    fd = os.open(root / "events.log", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (build_id + ":" + message + "\\n").encode())
    finally:
        os.close(fd)
'''
        swift = self.root / "tools/swift"
        swift.write_text(f"#!{sys.executable}\n" + common + '''
assert sys.argv.count("--arch") == 1
cpu = sys.argv[sys.argv.index("--arch") + 1]
assert cpu == "arm64"
binary_dir = root / ("fake-bin-" + cpu)
binary_dir.mkdir(exist_ok=True)
if "--show-bin-path" in sys.argv:
    print(binary_dir)
else:
    flags = [sys.argv[i + 1] for i, flag in enumerate(sys.argv) if flag == "-Xswiftc"]
    expected = ["-Xclang-linker", "-isysroot", "-Xclang-linker", str(root / "Xcode Beta/MacOSX.sdk")]
    assert any(flags[i:i + 4] == expected for i in range(len(flags))), flags
    edition = "local"
    if os.environ.get("SEATSIX_SYSTEM_PLAYER") == "1":
        edition = "system"
    elif "SEATSIX_DECODER_PREFIX" in os.environ:
        assert Path(os.environ["SEATSIX_DECODER_PREFIX"]).samefile(root / "decoder-sdk")
        edition = "full"
    event(edition + "-" + cpu)
    scratch = Path(sys.argv[sys.argv.index("--scratch-path") + 1]) if "--scratch-path" in sys.argv else root / ".build"
    tiny = scratch / "checkouts/TinyASRSwift"
    (tiny / "ThirdParty/Rust").mkdir(parents=True, exist_ok=True)
    for name in ["LICENSE", "NOTICE", "ThirdParty/Rust/COPYRIGHT-library.html"]:
        (tiny / name).write_text(name)
    event("build")
    event("configuration=" + sys.argv[sys.argv.index("-c") + 1])
    assert sys.argv[sys.argv.index("--product") + 1] == "Seat"
    (binary_dir / "Seat").write_text(build_id)
    (binary_dir / "Seat_SeatApp.bundle").mkdir(exist_ok=True)
    (binary_dir / "Theater_TheaterApp.bundle").mkdir(exist_ok=True)
''')
        swift.chmod(0o755)
        xcrun = self.root / "tools/xcrun"
        xcrun.write_text(f"#!{sys.executable}\n" + common + '''
assert sys.argv[1:3] == ["--sdk", "macosx"]
if sys.argv[3] == "actool":
    import plistlib
    def option(flag):
        return sys.argv[sys.argv.index(flag) + 1]
    assert option("--platform") == "macosx" and option("--minimum-deployment-target") == "14.0"
    accent = option("--accent-color")
    assert (Path(sys.argv[-1]) / (accent + ".colorset/Contents.json")).is_file()
    event("colors")
    failure = os.environ.get("SEATSIX_TEST_COLOR_FAILURE")
    if failure != "missing":
        (Path(option("--compile")) / "Assets.car").write_bytes(b"color-stub")
    info = {"NSAccentColorName": "Other" if failure == "mismatch" else accent}
    Path(option("--output-partial-info-plist")).write_bytes(plistlib.dumps({} if failure == "unresolved" else info))
    sys.exit(0)
print({"--show-sdk-path": root / "Xcode Beta/MacOSX.sdk", "--show-sdk-version": "26.5"}[sys.argv[3]])
''')
        xcrun.chmod(0o755)
        (self.root / "scripts/bundle-media-libraries.py").write_text(common + '''
if "--verify-linked-sdk" in sys.argv:
    assert sys.argv[1:3] == ["--verify-linked-sdk", "26.5"]
    assert (Path(sys.argv[3]) / "Contents/MacOS/Seat").read_text() == build_id
    event("linked-sdk")
    if os.environ.get("SEATSIX_TEST_WRONG_SDK") == "1":
        sys.exit(10)
''')
        uname = self.root / "tools/uname"
        uname.write_text('#!/bin/sh\necho "${SEATSIX_TEST_ARCH:-arm64}"\n')
        uname.chmod(0o755)
        python = self.root / "tools/python3"
        python.write_text(f"#!{sys.executable}\n" + common + '''
if len(sys.argv) > 1 and sys.argv[1] == "-":
    event("lock-request")
os.execv(sys.executable, [sys.executable] + sys.argv[1:])
''')
        python.chmod(0o755)
        (self.root / "scripts/sign-app.py").write_text(common + '''
import hashlib, json, plistlib
app = Path(sys.argv[1])
previous = Path(sys.argv[sys.argv.index("--previous-app") + 1]) if "--previous-app" in sys.argv else None
event("sign-start")
assert plistlib.loads((app / "Contents/Info.plist").read_bytes())["NSAccentColorName"] == "SeatAccent"
assert (app / "Contents/Resources/Assets.car").read_bytes() == b"color-stub"
event("mode=" + ("public" if "--public" in sys.argv else "local" if "--local" in sys.argv else "certificate"))
if previous and previous.exists():
    info = plistlib.loads((previous / "Contents/Info.plist").read_bytes())
    event("previous=" + (previous / "Contents/MacOS" / info["CFBundleExecutable"]).read_text())
if os.environ.get("SEATSIX_TEST_BLOCK_SIGN") == "1":
    deadline = time.monotonic() + 15
    while not (root / "allow-first-sign").exists():
        if time.monotonic() > deadline:
            sys.exit(20)
        time.sleep(0.01)
if os.environ.get("SEATSIX_TEST_FAIL_SIGN") == "1":
    sys.exit(8)
event("verify")
if os.environ.get("SEATSIX_TEST_FAIL_VERIFY") == "1":
    sys.exit(9)
manifest = {str(path.relative_to(app)): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in app.rglob("*") if path.is_file()}
(app / "test-signature.json").write_text(json.dumps(manifest, sort_keys=True))
event("signed")
''')

    def start_build(self, build_id, *, block_sign=False, fail_sign=False, fail_verify=False, arguments=(),
                    explicit_identity=None, start_new_session=False):
        environment = os.environ.copy()
        environment.pop("SEATSIX_SIGNING_IDENTITY", None)
        environment.pop("THEATER_SIGNING_IDENTITY", None)
        environment.update({
            "PATH": str(self.root / "tools") + os.pathsep + environment.get("PATH", ""),
            "SEATSIX_TEST_ROOT": str(self.root),
            "SEATSIX_TEST_BUILD_ID": build_id,
            "SEATSIX_TEST_BLOCK_SIGN": "1" if block_sign else "0",
            "SEATSIX_TEST_FAIL_SIGN": "1" if fail_sign else "0",
            "SEATSIX_TEST_FAIL_VERIFY": "1" if fail_verify else "0",
        })
        if explicit_identity is not None:
            environment["SEATSIX_SIGNING_IDENTITY"] = explicit_identity
        process = subprocess.Popen(["/bin/bash", "scripts/build-app.sh", *arguments], cwd=self.root,
                                   env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, start_new_session=start_new_session)
        self.processes.append(process)
        return process

    def events(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def wait_for(self, event):
        deadline = time.monotonic() + 5
        while event not in self.events():
            if time.monotonic() > deadline:
                self.fail(f"Timed out waiting for {event}; events: {self.events()}")
            time.sleep(0.01)

    def complete(self, process):
        output, errors = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 0, errors)
        self.assertEqual(output.count("Built: "), 1)

    def assert_only_seat(self, app):
        self.assertTrue(app.is_dir())
        self.assertFalse(app.is_symlink())
        # Include dangling links, which would pass an exists() check.
        self.assertEqual(list(app.parent.glob("*.app")), [app])

    def test_clean_and_repeated_local_builds_publish_only_seat(self):
        self.app.rename(self.root / "fixture.app")
        for build_id, arguments in (("debug", ("debug", "--local")),
                                    ("release", ("release", "--local")),
                                    ("certificate", ())):
            with self.subTest(build_id=build_id):
                self.complete(self.start_build(build_id, arguments=arguments))
                self.assert_only_seat(self.app)
                self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), build_id)

    def test_local_build_removes_only_known_legacy_links(self):
        self.previous_brand.symlink_to(self.app.name)
        self.legacy.symlink_to(self.app.name)
        self.complete(self.start_build("cleanup", arguments=("release", "--local")))
        self.assert_only_seat(self.app)

        # An older build could leave a chain of broken links after removal.
        self.app.rename(self.root / "removed.app")
        self.previous_brand.symlink_to(self.app.name)
        self.legacy.symlink_to(self.previous_brand.name)
        self.complete(self.start_build("restore"))
        self.assert_only_seat(self.app)

    def test_concurrent_builds_serialize_from_swift_through_publication(self):
        first = self.start_build("A", block_sign=True)
        self.wait_for("A:sign-start")
        second = self.start_build("B")
        self.wait_for("B:lock-request")
        # The second process has reached the lock wrapper while the first is
        # deliberately held in signing. It must not touch shared Swift output.
        deadline = time.monotonic() + 0.3
        while time.monotonic() < deadline:
            self.assertNotIn("B:build", self.events())
            self.assertIsNone(second.poll())
            time.sleep(0.01)
        self.gate.touch()
        self.complete(first)
        self.complete(second)
        events = self.events()
        self.assertLess(events.index("A:signed"), events.index("B:build"))
        self.assertIn("A:previous=old", events)
        self.assertIn("B:previous=A", events)
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "B")
        self.assertFalse((self.app / "Seat.app").exists())
        manifest = json.loads((self.app / "test-signature.json").read_text())
        actual = {str(path.relative_to(self.app)): hashlib.sha256(path.read_bytes()).hexdigest()
                  for path in self.app.rglob("*") if path.is_file() and path.name != "test-signature.json"}
        self.assertEqual(actual, manifest)
        self.assertEqual(list((self.root / "build").glob(".Seat.*")), [])

    def test_failed_signing_preserves_old_bundle_and_releases_build_lock(self):
        before = {str(path.relative_to(self.app)): path.read_bytes()
                  for path in self.app.rglob("*") if path.is_file()}
        failed = self.start_build("failed", fail_sign=True)
        output, errors = failed.communicate(timeout=10)
        self.assertNotEqual(failed.returncode, 0, errors)
        self.assertNotIn("Built: ", output)
        after = {str(path.relative_to(self.app)): path.read_bytes()
                 for path in self.app.rglob("*") if path.is_file()}
        self.assertEqual(after, before)
        self.assertEqual(list((self.root / "build").glob(".Seat.*")), [])
        successful = self.start_build("recovery")
        self.complete(successful)
        self.assertIn("recovery:previous=old", self.events())
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "recovery")

    def test_player_bridge_requires_an_apple_arm64_target(self):
        header = BUILD_SCRIPT.parents[1] / "Sources/CMPV/include/CMPV.h"
        clang = ["xcrun", "--sdk", "macosx", "clang", "-arch", "arm64", "-E", "-x", "c"]
        subprocess.run([*clang, header], check=True, stdout=subprocess.DEVNULL)
        # Simulate missing target macros without compiling code for another architecture.
        for macro in ("__arm64__", "__APPLE__"):
            with self.subTest(macro=macro):
                rejected = subprocess.run([*clang, "-U" + macro, header], text=True,
                                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                self.assertNotEqual(rejected.returncode, 0)
                self.assertIn("Seat requires an Apple Silicon (arm64) target.", rejected.stderr)

    def test_intel_host_is_rejected_before_build(self):
        with mock.patch.dict(os.environ, {"SEATSIX_TEST_ARCH": "x86_64"}):
            for mode in ("--local", "--public", "--full"):
                with self.subTest(mode=mode):
                    failed = self.start_build("intel", arguments=("release", mode))
                    _, errors = failed.communicate(timeout=10)
                    self.assertNotEqual(failed.returncode, 0)
                    self.assertIn("Apple Silicon", errors)
                    self.assertEqual(self.events(), [])
                    self.assertTrue((self.app / "original-marker").exists())

    def test_explicit_local_release_is_forwarded_and_publishes_verified_bundle(self):
        local = self.start_build("local", arguments=("release", "--local"))
        self.complete(local)
        self.assertIn("local:local-arm64", self.events())
        self.assertEqual(self.events().count("local:build"), 1)
        self.assertIn("local:configuration=release", self.events())
        self.assertLess(self.events().index("local:linked-sdk"), self.events().index("local:sign-start"))
        self.assertIn("local:mode=local", self.events())
        self.assertIn("local:verify", self.events())
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "local")
        self.assertTrue((self.app / "test-signature.json").exists())
        self.assert_only_seat(self.app)
        plist = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.assertEqual([plist[key] for key in ("CFBundleExecutable", "CFBundleDisplayName", "CFBundleName")],
                         ["Seat"] * 3)
        self.assertEqual(plist["CFBundleIdentifier"], "com.theater.mac")
        resources = self.app / "Contents/Resources"
        self.assertEqual((resources / plist["CFBundleIconFile"]).read_bytes(), b"icon-stub")
        self.assertTrue((resources / "Seat_SeatApp.bundle").is_dir())
        self.assertFalse((resources / "Theater_TheaterApp.bundle").exists())
        self.assertEqual(list((self.root / "build").glob(".Seat.*")), [])

    def test_public_release_is_arm64_only_and_keeps_local_app_separate(self):
        self.previous_brand.symlink_to(self.app.name)
        self.complete(self.start_build("public", arguments=("release", "--public")))
        self.assertIn("public:system-arm64", self.events())
        self.assertIn("public:linked-sdk", self.events())
        self.assertEqual(self.events().count("public:build"), 1)
        self.assertIn("public:mode=public", self.events())
        app = self.root / "build/public/Seat.app"
        self.assertEqual((app / "Contents/MacOS/Seat").read_text(), "public")
        self.assertEqual((app / "Contents/Resources/LICENSE").read_text(), "test license")
        self.assertFalse((app / "Contents/Frameworks").exists())
        self.assertFalse((app / "Contents/Resources/Third-Party-Media.md").exists())
        self.assert_only_seat(app)
        self.assertEqual(os.readlink(self.previous_brand), self.app.name)
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "old")

    def test_full_release_is_arm64_only_and_embeds_third_party_notices(self):
        self.legacy.symlink_to(self.app.name)
        sdk = self.root / "decoder-sdk"
        for path in ("include/mpv/client.h", "lib/libmpv.dylib", "ThirdPartyNotices/COPYING"):
            (sdk / path).parent.mkdir(parents=True, exist_ok=True)
            (sdk / path).write_text("fixture")
        with mock.patch.dict(os.environ, {"SEATSIX_DECODER_PREFIX": str(sdk), "SEATSIX_SYSTEM_PLAYER": "1"}):
            self.complete(self.start_build("full", arguments=("release", "--full")))
        self.assertIn("full:full-arm64", self.events())
        self.assertIn("full:linked-sdk", self.events())
        self.assertEqual(self.events().count("full:build"), 1)
        self.assertIn("full:mode=public", self.events())
        app = self.root / "build/full/Seat.app"
        self.assertEqual((app / "Contents/Resources/ThirdPartyNotices/COPYING").read_text(), "fixture")
        tiny = app / "Contents/Resources/TinyASRNotices"
        self.assertEqual((tiny / "NOTICE").read_text(), "NOTICE")
        self.assertEqual((tiny / "LICENSE").read_text(), "LICENSE")
        self.assertEqual((tiny / "Silero-VAD-LICENSE").read_text(), "Silero MIT")
        self.assertTrue((tiny / "ThirdParty/Rust/COPYRIGHT-library.html").is_file())
        self.assertEqual((app / "Contents/MacOS/Seat").read_text(), "full")
        self.assert_only_seat(app)
        self.assertEqual(os.readlink(self.legacy), self.app.name)
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "old")

    def test_linking_the_deployment_target_as_sdk_keeps_the_previous_app(self):
        with mock.patch.dict(os.environ, {"SEATSIX_TEST_WRONG_SDK": "1"}):
            process = self.start_build("old-sdk", arguments=("release", "--local"))
            output, errors = process.communicate(timeout=10)
        self.assertNotEqual(process.returncode, 0, errors)
        self.assertIn("old-sdk:linked-sdk", self.events())
        self.assertNotIn("old-sdk:sign-start", self.events())
        self.assertNotIn("Built: ", output)
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "old")
        self.assertTrue((self.app / "original-marker").exists())

    def test_local_signing_and_verification_failure_preserve_published_bundle(self):
        self.previous_brand.symlink_to(self.app.name)
        self.legacy.symlink_to(self.previous_brand.name)
        before = {str(path.relative_to(self.app)): path.read_bytes()
                  for path in self.app.rglob("*") if path.is_file()}
        for phase in ("sign", "verify"):
            with self.subTest(phase=phase):
                failed = self.start_build(phase, arguments=("release", "--local"),
                                          fail_sign=phase == "sign", fail_verify=phase == "verify")
                output, errors = failed.communicate(timeout=10)
                self.assertNotEqual(failed.returncode, 0, errors)
                self.assertNotIn("Built: ", output)
                after = {str(path.relative_to(self.app)): path.read_bytes()
                         for path in self.app.rglob("*") if path.is_file()}
                self.assertEqual(after, before)
                self.assertEqual(os.readlink(self.previous_brand), self.app.name)
                self.assertEqual(os.readlink(self.legacy), self.previous_brand.name)
                self.assertEqual(list((self.root / "build").glob(".Seat.*")), [])
        recovery = self.start_build("recovery", arguments=("--local",))
        self.complete(recovery)
        self.assert_only_seat(self.app)
        self.assertIn("recovery:configuration=debug", self.events())
        self.assertIn("recovery:previous=old", self.events())

    def test_invalid_arguments_or_local_identity_conflict_do_not_build_or_publish(self):
        before = {str(path.relative_to(self.app)): path.read_bytes()
                  for path in self.app.rglob("*") if path.is_file()}
        cases = [
            (("unknown",), None), (("release", "extra"), None),
            (("release", "debug"), None), (("--local", "--local"), None),
            (("release", "--loc"), None), (("release", "--unknown"), None),
            (("release", "--local"), "A" * 40), (("--local",), ""),
        ]
        for arguments, explicit in cases:
            with self.subTest(arguments=arguments, explicit=explicit):
                failed = self.start_build("invalid", arguments=arguments, explicit_identity=explicit)
                output, errors = failed.communicate(timeout=10)
                self.assertEqual(failed.returncode, 2, errors)
                self.assertNotIn("Built: ", output)
                self.assertEqual(self.events(), [])
                after = {str(path.relative_to(self.app)): path.read_bytes()
                         for path in self.app.rglob("*") if path.is_file()}
                self.assertEqual(after, before)

    def install_legacy_bundle(self, path, executable):
        self.app.rename(path)
        info = path / "Contents/Info.plist"
        metadata = plistlib.loads(info.read_bytes())
        metadata["CFBundleExecutable"] = executable
        info.write_bytes(plistlib.dumps(metadata))
        (path / "Contents/MacOS/Seat").rename(path / "Contents/MacOS" / executable)

    def test_first_upgrade_uses_previous_signature_and_preserves_legacy_entry(self):
        self.install_legacy_bundle(self.legacy, "Theater")
        failure = self.start_build("bad", fail_verify=True)
        self.assertNotEqual(failure.wait(timeout=10), 0)
        self.assertFalse(self.app.exists())
        self.assertFalse(self.legacy.is_symlink())
        self.assertTrue((self.legacy / "original-marker").is_file())
        self.complete(self.start_build("upgrade"))
        self.assertIn("upgrade:previous=old", self.events())
        self.assertFalse(self.legacy.is_symlink())
        self.assertEqual((self.legacy / "Contents/MacOS/Theater").read_text(), "old")
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "upgrade")
        self.assertFalse(os.path.lexists(self.previous_brand))

    def test_local_build_preserves_real_seatsix_bundle_and_removes_theater_link(self):
        self.install_legacy_bundle(self.previous_brand, "SeatSix")
        self.legacy.symlink_to(self.previous_brand.name)
        self.complete(self.start_build("seat", arguments=("release", "--local")))
        self.assertIn("seat:previous=old", self.events())
        self.assertFalse(os.path.lexists(self.legacy))
        self.assertFalse(self.previous_brand.is_symlink())
        self.assertEqual((self.previous_brand / "Contents/MacOS/SeatSix").read_text(), "old")
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "seat")

    def check_interrupted_publication(self, cause):
        # Interrupt each real rename before the publisher can register its rollback.
        publisher = self.root / "scripts/publish-app.py"
        original = publisher.read_text()
        wrapper = '''import os, signal, sys
from pathlib import Path
rename = Path.rename
def interrupt_after_rename(source, target):
    result = rename(source, target)
    if source.name == {source!r} and target.name == {target!r}:
        print("interrupting publication", file=sys.stderr, flush=True)
        {interrupt}
    return result
Path.rename = interrupt_after_rename
'''
        interrupt = ("os.killpg(os.getpgrp(), signal.SIGINT)" if cause == signal.SIGINT
                     else "os.kill(os.getpid(), signal.SIGTERM)")

        def interrupt_at(source, target):
            publisher.write_text(wrapper.format(source=source, target=target, interrupt=interrupt) + original)
            build = self.start_build("interrupted", start_new_session=True)
            output, errors = build.communicate(timeout=10)
            self.assertIn("interrupting publication", errors)
            self.assertNotIn("Built: ", output)
            if cause == signal.SIGINT:
                self.assertEqual(build.returncode, 130)
            else:
                self.assertNotEqual(build.returncode, 0)
            self.assertEqual(list(self.app.parent.glob(".Seat.*")), [])

        self.previous_brand.symlink_to(self.app.name)
        self.legacy.symlink_to(self.previous_brand.name)
        for source, target in [("Seat.app", "previous-Seat.app"),
                               ("Seat.app", "Seat.app"),
                               ("SeatSix.app", "previous-SeatSix.app"),
                               ("Theater.app", "previous-Theater.app")]:
            with self.subTest(source=source, target=target):
                interrupt_at(source, target)
                self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "old")
                self.assertEqual(os.readlink(self.previous_brand), self.app.name)
                self.assertEqual(os.readlink(self.legacy), self.previous_brand.name)

        # A first upgrade has no previous Seat.app to restore.
        self.previous_brand.unlink()
        self.install_legacy_bundle(self.previous_brand, "SeatSix")
        for source, target in [("Seat.app", "Seat.app"), ("Theater.app", "previous-Theater.app")]:
            with self.subTest(first_upgrade=True, source=source, target=target):
                interrupt_at(source, target)
                self.assertFalse(os.path.lexists(self.app))
                self.assertFalse(self.previous_brand.is_symlink())
                self.assertEqual(os.readlink(self.legacy), self.previous_brand.name)
                self.assertEqual((self.previous_brand / "Contents/MacOS/SeatSix").read_text(), "old")

        publisher.write_text(original)
        self.complete(self.start_build("recovery"))
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "recovery")
        self.assertEqual((self.previous_brand / "Contents/MacOS/SeatSix").read_text(), "old")
        self.assertFalse(os.path.lexists(self.legacy))

    def test_interrupted_publication_preserves_both_original_app_entries(self):
        self.check_interrupted_publication(signal.SIGTERM)

    def test_ctrl_c_during_publication_restores_original_entries(self):
        self.check_interrupted_publication(signal.SIGINT)

    def test_interrupted_retirement_preserves_replaced_file_and_collision(self):
        publisher = self.root / "scripts/publish-app.py"
        original = publisher.read_text()
        wrapper = '''import os, signal, sys
from pathlib import Path
rename = Path.rename
def race_with_retirement(source, target):
    if source.name != "SeatSix.app" or target.name != "previous-SeatSix.app":
        return rename(source, target)
    source.unlink()
    source.write_text("replacement")
    rename(source, target)
    if {collision}:
        source.write_text("new occupant")
    print("interrupting retirement", file=sys.stderr, flush=True)
    os.kill(os.getpid(), signal.SIGTERM)
Path.rename = race_with_retirement
'''
        for collision in (False, True):
            with self.subTest(collision=collision):
                self.previous_brand.symlink_to(self.app.name)
                publisher.write_text(wrapper.format(collision=collision) + original)
                build = self.start_build("race", arguments=("release", "--local"))
                _, errors = build.communicate(timeout=10)
                self.assertIn("interrupting retirement", errors)
                self.assertNotEqual(build.returncode, 0)
                self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "old")
                staging = list(self.app.parent.glob(".Seat.*"))
                if collision:
                    self.assertEqual(self.previous_brand.read_text(), "new occupant")
                    self.assertEqual(len(staging), 1)
                    self.assertEqual((staging[0] / "previous-SeatSix.app").read_text(), "replacement")
                    self.assertIn(staging[0].name, errors)
                else:
                    self.assertEqual(self.previous_brand.read_text(), "replacement")
                    self.assertEqual(staging, [])
                self.previous_brand.unlink()

    def test_missing_icon_stops_publication_before_signing(self):
        (self.root / "icon/Seat.png").unlink()
        failed = self.start_build("icon")
        self.assertNotEqual(failed.wait(timeout=10), 0)
        self.assertNotIn("icon:sign-start", self.events())
        self.assertFalse(self.legacy.exists())
        self.assertTrue((self.app / "original-marker").is_file())

    def test_incomplete_color_catalog_stops_publication_before_signing(self):
        for failure in ("missing", "unresolved", "mismatch"):
            with self.subTest(failure=failure), mock.patch.dict(os.environ, {"SEATSIX_TEST_COLOR_FAILURE": failure}):
                process = self.start_build(failure, arguments=("release", "--local"))
                output, errors = process.communicate(timeout=10)
                self.assertNotEqual(process.returncode, 0)
                self.assertIn("SeatAccent", errors)
                self.assertNotIn("Built: ", output)
                self.assertIn(f"{failure}:colors", self.events())
                self.assertNotIn(f"{failure}:sign-start", self.events())
                self.assertTrue((self.app / "original-marker").is_file())
                self.assertEqual(list(self.app.parent.glob(".Seat.*")), [])

    def test_real_accent_catalog_has_light_and_dark_colors_in_the_main_bundle(self):
        resources = self.app / "Contents/Resources"
        resources.mkdir()
        result = subprocess.run(["/bin/bash", self.root / "scripts/build-app-colors.sh", self.app],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        entries = json.loads(subprocess.check_output(["xcrun", "--sdk", "macosx", "assetutil", "--info",
                                                      resources / "Assets.car"]))
        colors = {entry.get("Appearance", "NSAppearanceNameSystem"): entry["Color components"]
                  for entry in entries if entry.get("AssetType") == "Color" and entry.get("Name") == "SeatAccent"}
        for appearance, rgba in (("NSAppearanceNameSystem", [0xC8 / 255, 0x10 / 255, 0x2E / 255, 1]),
                                 ("NSAppearanceNameDarkAqua", [0.65, 0.87, 0.78, 1])):
            with self.subTest(appearance=appearance):
                self.assertEqual([round(value, 3) for value in colors[appearance]], [round(value, 3) for value in rgba])

    def test_unrelated_directory_or_link_at_legacy_path_is_preserved(self):
        for path in (self.legacy, self.previous_brand):
            with self.subTest(path=path.name):
                path.mkdir()
                marker = path / "keep"
                marker.write_text("keep")
                self.assertNotEqual(self.start_build("directory").wait(timeout=10), 0)
                self.assertEqual(marker.read_text(), "keep")
                self.assertTrue((self.app / "original-marker").exists())
                moved = self.root / path.name
                path.rename(moved)
                # An absolute user link may resolve to the same bundle but
                # was never written by the build script.
                for target in (moved, self.app):
                    path.symlink_to(target)
                    self.assertNotEqual(self.start_build("symlink").wait(timeout=10), 0)
                    self.assertEqual(os.readlink(path), str(target))
                    self.assertTrue((self.app / "original-marker").exists())
                    path.unlink()

    def test_master_icon_has_full_macos_resolution(self):
        source = BUILD_SCRIPT.parents[1] / "icon/Seat.png"
        header = source.read_bytes()[:33]
        self.assertEqual(header[:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(header[12:16], b"IHDR")
        self.assertEqual(struct.unpack(">II", header[16:24]), (1024, 1024))

    def test_real_icon_round_trips_at_all_finder_and_retina_sizes(self):
        output = self.root / "Seat.icns"
        source = BUILD_SCRIPT.parents[1] / "icon/Seat.png"
        subprocess.run(["/bin/bash", BUILD_SCRIPT.with_name("build-icon.sh"), source, self.root, output],
                       check=True)
        self.assert_icon_sizes(output)

    def assert_icon_sizes(self, output):
        decoded = self.root / "Decoded.iconset"
        subprocess.run(["/usr/bin/iconutil", "-c", "iconset", output, "-o", decoded], check=True)
        for points in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ""), (2, "@2x")):
                with self.subTest(points=points, scale=scale):
                    image = (decoded / f"icon_{points}x{points}{suffix}.png").read_bytes()
                    self.assertEqual(struct.unpack(">II", image[16:24]), (points * scale,) * 2)

    def run_icon_fallback(self, staging, decoder=None):
        # Force only the encoder to fail in a temporary copy. Keep the real
        # artwork, sips, and (unless simulating a failed decode) iconutil.
        script = BUILD_SCRIPT.with_name("build-icon.sh").read_text()
        encoder = '/usr/bin/iconutil -c icns "$iconset" -o "$output"'
        self.assertIn(encoder, script)
        script = script.replace(encoder, "false")
        if decoder is not None:
            command = '/usr/bin/iconutil -c iconset "$output" -o "$decoded"'
            self.assertIn(command, script)
            script = script.replace(command, decoder)
        temporary_script = staging / "build-icon.sh"
        temporary_script.write_text(script)
        source = BUILD_SCRIPT.parents[1] / "icon/Seat.png"
        result = subprocess.run(["/bin/bash", temporary_script, source, staging, staging / "Seat.icns"],
                                capture_output=True, text=True)
        self.assertIn("ICNS container fallback", result.stderr)
        return result

    def test_icon_fallback_round_trips_when_system_encoder_fails(self):
        result = self.run_icon_fallback(self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_icon_sizes(self.root / "Seat.icns")

    def test_icon_fallback_rejects_failed_stale_or_invalid_decode(self):
        for name, decoder in (
            ("failure", 'cp -R "$iconset" "$decoded" && false'),
            ("stale", 'cp -R "$iconset" "$2/Seat-roundtrip.iconset"'),
            ("wrong-size", 'cp -R "$iconset" "$decoded" && cp "$iconset/icon_32x32.png" "$decoded/icon_16x16.png"'),
        ):
            with self.subTest(name=name):
                staging = self.root / name
                staging.mkdir()
                result = self.run_icon_fallback(staging, decoder)
                self.assertNotEqual(result.returncode, 0, result.stderr)

    def test_default_signing_failure_never_retries_local_mode(self):
        failed = self.start_build("default", fail_sign=True)
        output, errors = failed.communicate(timeout=10)
        self.assertNotEqual(failed.returncode, 0, errors)
        self.assertNotIn("Built: ", output)
        self.assertEqual(self.events().count("default:sign-start"), 1)
        self.assertIn("default:mode=certificate", self.events())
        self.assertNotIn("default:mode=local", self.events())
        self.assertEqual((self.app / "Contents/MacOS/Seat").read_text(), "old")


if __name__ == "__main__":
    unittest.main()
