"""Exercise the public release protocol against disposable tags and a local GitHub fixture."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PUBLISH = ROOT / "scripts/publish-github-release.sh"
TAG = "v0.1.3"
NAME = f"Seat-{TAG[1:]}-arm64.dmg"
SOURCE = f"Seat-{TAG[1:]}-decoder-sources.tar.gz"

# Model draft creation, upload, download, publication, and an interruption.
GH = r'''
import os, shutil, sys, subprocess
from pathlib import Path
args = sys.argv[1:]
store = Path(os.environ["RELEASE_FIXTURE"])
state = store / "state"
if args[0] == "api":
    if state.exists():
        print(state.read_text())
elif args[:2] == ["release", "create"]:
    assert "--draft" in args and not state.exists()
    assert args[args.index("--title") + 1] == "Seat " + args[2][1:]
    notes = Path(args[args.index("--notes-file") + 1]).read_text()
    assert "把 Seat 拖入" in notes
    assert "Apple Silicon" in notes and "Intel" not in notes
    assert "⌘Q" in notes and notes.count("SeatSix.app") == 1 and "保留共享数据" in notes
    (store.parent / "notes.md").write_text(notes)
    state.write_text("resume")
elif args[:2] == ["release", "upload"]:
    assert state.read_text() == "resume"
    for asset in args[3:args.index("--clobber")]:
        shutil.copyfile(asset, store / Path(asset).name)
        if os.environ.get("INTERRUPT_UPLOAD"):
            sys.exit(1)
elif args[:2] == ["release", "download"]:
    output = Path(args[args.index("--dir") + 1])
    for file in store.iterdir():
        if file != state:
            shutil.copyfile(file, output / file.name)
    if os.environ.get("CORRUPT_DOWNLOAD"):
        (output / os.environ["CORRUPT_DOWNLOAD"]).write_bytes(b"corrupt")
    if os.environ.get("MOVE_TAG"):
        subprocess.run(["git", "-C", os.environ["REMOTE_FIXTURE"], "tag", "-f", args[2], "HEAD~1"], check=True)
elif args[:2] == ["release", "edit"]:
    assert "--draft=false" in args and state.read_text() == "resume"
    state.write_text("existing")
else:
    sys.exit(2)
'''


class GitHubReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.remote = root / "origin"
        self.checkout = root / "checkout"
        self.assets = root / "assets"
        self.store = root / "draft"
        for path in (self.remote, self.assets, self.store):
            path.mkdir()
        self.git(self.remote, "init", "-q")
        for key, value in (("user.name", "Fixture"), ("user.email", "fixture@example.invalid"),
                           ("commit.gpgsign", "false"), ("tag.gpgsign", "false")):
            self.git(self.remote, "config", key, value)
        for title in ("previous", "tested"):
            self.git(self.remote, "commit", "--allow-empty", "-qm", title)
        self.git(self.remote, "tag", "-a", TAG, "-m", "release")
        self.commit = self.git(self.remote, "rev-parse", "HEAD")
        self.git(root, "clone", "-q", str(self.remote), str(self.checkout))
        fake = root / "gh"
        fake.write_text(f"#!{sys.executable}\n" + GH)
        fake.chmod(0o755)
        self.env = {**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"],
                    "RELEASE_FIXTURE": str(self.store), "REMOTE_FIXTURE": str(self.remote)}
        self.write_assets(TAG)

    def write_assets(self, tag):
        version = tag[1:]
        for name, payload in ((f"Seat-{version}-arm64.dmg", b"synthetic disk image"),
                              (f"Seat-{version}-decoder-sources.tar.gz", b"corresponding source")):
            (self.assets / name).write_bytes(payload)
            (self.assets / (name + ".sha256")).write_text(f"{hashlib.sha256(payload).hexdigest()}  {name}\n")

    @staticmethod
    def git(path, *arguments):
        return subprocess.run(["git", "-C", path, *arguments], capture_output=True,
                              text=True, check=True).stdout.strip()

    def publish(self, tag=TAG, **settings):
        return subprocess.run([PUBLISH, tag, self.commit, self.assets], cwd=self.checkout,
                              capture_output=True, text=True, env={**self.env, **settings})

    def test_v013_notes_explain_highlights_and_apple_silicon_requirement(self):
        result = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        notes = (self.store.parent / "notes.md").read_text()
        for phrase in ("首页", "详情页", "Logo", "侧边栏", "音轨和字幕", "选集"):
            self.assertIn(phrase, notes)
        self.assertIn("仅适用于运行 macOS 14 或更高版本的 Apple Silicon Mac", notes)
        self.assertEqual(notes.count("下载 DMG"), 1)

    def test_v014_notes_match_installer_and_limit_server_and_subtitle_claims(self):
        tag = "v0.1.4"
        self.git(self.remote, "tag", tag, self.commit)
        self.assets = self.assets.parent / "v014"
        self.assets.mkdir()
        self.write_assets(tag)
        result = self.publish(tag=tag)
        self.assertEqual(result.returncode, 0, result.stderr)
        notes = (self.store.parent / "notes.md").read_text()
        for text in ("Emby", "Jellyfin", "Plex", "飞牛私有云", "极空间影视", "绿联云", "KinoFlow",
                     "仅支持原片直放", "v0.1.4/docs/media-servers.md", "画中画", "预加载",
                     "macOS 15", "macOS 26", "macOS 14", "Apple Silicon", "ad-hoc"):
            self.assertIn(text, notes)
        self.assertNotIn("0.1.3", notes)

    def test_interrupted_upload_can_resume_matching_draft(self):
        self.assertNotEqual(self.publish(INTERRUPT_UPLOAD="1").returncode, 0)
        self.assertEqual((self.store / "state").read_text(), "resume")
        result = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.store / "state").read_text(), "existing")
        self.assertEqual({p.name for p in self.store.iterdir()} - {"state"},
                         {NAME, NAME + ".sha256", SOURCE, SOURCE + ".sha256"})
        self.assertNotEqual(self.publish().returncode, 0)  # never overwrite a published version

    def test_source_is_required_before_draft_creation(self):
        (self.assets / SOURCE).unlink()
        self.assertNotEqual(self.publish().returncode, 0)
        self.assertFalse((self.store / "state").exists())

    def test_draft_with_corrupt_download_or_unexpected_asset_stays_private(self):
        result = self.publish(CORRUPT_DOWNLOAD=SOURCE)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Checksum does not match", result.stderr)
        (self.store / "unexpected.txt").write_text("unexpected")
        result = self.publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unexpected or missing", result.stderr)
        self.assertEqual((self.store / "state").read_text(), "resume")

    def test_retargeted_tag_cannot_publish_already_uploaded_assets(self):
        result = self.publish(MOVE_TAG="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no longer identifies", result.stderr)
        self.assertEqual((self.store / "state").read_text(), "resume")
