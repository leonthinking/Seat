"""Check local-only scope selection without launching GUI or media services."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts import test_changes as selection

ROOT = Path(__file__).resolve().parents[1]


class SelectionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.filemode", "true")
        for path in (
            "README.md", "docs/guide.md", "website/index.html", "website/assets/site.js",
            "website/vercel.json", "Sources/SeatApp/View.swift", "tests/test_bilingual_website.py",
            "docs/private.md",
        ):
            self.write(path, "original\n")
        # This path is present in the synthetic development repository but is
        # deliberately not approved by its public-source manifest.
        self.write(selection.MANIFEST, "\n".join((
            "README.md", "docs/guide.md", "website/index.html", "website/assets/site.js",
            "website/vercel.json", "Sources/SeatApp/View.swift", "tests/test_bilingual_website.py",
            selection.MANIFEST, "scripts/test.sh", "scripts/test_changes.py",
        )) + "\n")
        for name in ("test.sh", "test_changes.py"):
            shutil.copy2(ROOT / "scripts" / name, self.repo / "scripts" / name)
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.repo), *args])

    def write(self, path, content):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)

    def check(self, scope, base="HEAD"):
        found, paths, commands = selection.plan(self.repo, base)
        self.assertEqual(found, scope)
        self.assertEqual(commands, selection.CONTENT if scope == "content" else selection.FULL)
        return paths

    def test_clean_checkout_is_full_not_a_fake_pass(self):
        self.assertEqual(self.check("full"), set())

    def test_content_staged_unstaged_and_committed_changes(self):
        self.write("README.md", "staged")
        self.git("add", "README.md")
        self.write("website/assets/site.js", "working")
        self.assertEqual(self.check("content"), {"README.md", "website/assets/site.js"})
        self.git("add", ".")
        self.git("commit", "-qm", "content change")
        self.assertEqual(self.check("content", "HEAD^"), {"README.md", "website/assets/site.js"})

    def test_reversed_staged_native_change_is_not_hidden(self):
        self.write("Sources/SeatApp/View.swift", "staged")
        self.git("add", "Sources/SeatApp/View.swift")
        self.write("Sources/SeatApp/View.swift", "original\n")
        self.write("README.md", "content")
        self.assertEqual(self.check("full"), {"README.md", "Sources/SeatApp/View.swift"})

    def test_native_test_manifest_private_and_deployment_config_are_full(self):
        for path in ("Sources/SeatApp/View.swift", "tests/test_bilingual_website.py",
                     selection.MANIFEST, "docs/private.md", "website/vercel.json"):
            with self.subTest(path=path):
                original = (self.repo / path).read_text()
                self.write(path, original + "changed")
                self.assertEqual(self.check("full"), {path})
                self.write(path, original)

    def test_untracked_added_deleted_and_renamed_files_are_full(self):
        self.write("website/new.html", "new")
        self.assertEqual(self.check("full"), {"website/new.html"})
        self.git("add", "website/new.html")
        self.assertEqual(self.check("full"), {"website/new.html"})
        self.git("reset", "-q", "HEAD", "--", "website/new.html")
        (self.repo / "website/new.html").unlink()
        (self.repo / "docs/guide.md").unlink()
        self.assertEqual(self.check("full"), {"docs/guide.md"})
        self.git("restore", "docs/guide.md")
        self.git("mv", "docs/guide.md", "website/moved.html")
        self.assertEqual(self.check("full"), {"docs/guide.md", "website/moved.html"})

    def test_type_mode_and_hidden_index_changes_are_full(self):
        doc = self.repo / "docs/guide.md"
        doc.chmod(0o755)
        self.assertEqual(self.check("full"), {"docs/guide.md"})
        doc.chmod(0o644)
        doc.unlink()
        doc.symlink_to("../README.md")
        self.assertEqual(self.check("full"), {"docs/guide.md"})
        doc.unlink()
        self.git("restore", "docs/guide.md")
        self.git("update-index", "--assume-unchanged", "Sources/SeatApp/View.swift")
        self.write("Sources/SeatApp/View.swift", "hidden")
        self.write("README.md", "content")
        self.check("full")
        self.git("update-index", "--no-assume-unchanged", "Sources/SeatApp/View.swift")
        self.check("full")

    def test_ignored_artifacts_do_not_hide_unreviewed_inputs(self):
        self.write(".gitignore", ".build/\nbuild/\n__pycache__/\nhidden-source.swift\n")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "ignore fixture")
        self.write("README.md", "content")
        self.write(".build/cache", "generated")
        self.write("scripts/__pycache__/module.pyc", "generated")
        self.assertEqual(self.check("content"), {"README.md"})
        self.write("Sources/SeatApp/hidden-source.swift", "untracked input")
        self.check("full")

    def test_ignored_nested_source_and_suspicious_cache_are_full(self):
        self.write(".gitignore", ".build/\nbuild/\n__pycache__/\n")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "ignore fixture")
        self.write("README.md", "content")
        self.write("scripts/__pycache__/ordinary.pyc", "generated")
        self.write("scripts/__pycache__/ordinary.pyo", "generated")
        self.assertEqual(self.check("content"), {"README.md"})
        hidden = "Sources/SeatApp/__pycache__/Hidden.swift"
        self.write(hidden, "swift source")
        self.assertEqual(self.check("full"), {"README.md", hidden})
        (self.repo / hidden).unlink()
        cache = self.repo / "scripts/__pycache__/ordinary.pyc"
        cache.chmod(0o755)
        self.assertEqual(self.check("full"), {"README.md", "scripts/__pycache__/ordinary.pyc"})
        cache.unlink()
        cache.symlink_to("../../README.md")
        self.assertEqual(self.check("full"), {"README.md", "scripts/__pycache__/ordinary.pyc"})
        cache.unlink()
        self.assertEqual(self.check("content"), {"README.md"})

    def test_build_output_links_are_not_a_hidden_external_input(self):
        self.write(".gitignore", ".build/\nbuild/\n")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "ignore fixture")
        self.write("README.md", "content")
        self.write(".build/cache", "generated")
        (self.repo / ".build/internal").symlink_to("cache")
        self.assertEqual(self.check("content"), {"README.md"})
        (self.repo / ".build/external").symlink_to("../README.md")
        self.assertEqual(self.check("full"), {"README.md", ".build/external"})
        (self.repo / ".build/external").unlink()
        (self.repo / ".build/internal").unlink()
        (self.repo / ".build/cache").unlink()
        (self.repo / ".build").rmdir()
        (self.repo / ".build").symlink_to("docs", target_is_directory=True)
        self.assertEqual(self.check("full"), {"README.md", ".build"})

    def test_ds_store_directory_or_link_cannot_hide_sources(self):
        self.write(".gitignore", ".DS_Store\n")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "ignore fixture")
        self.write("README.md", "content")
        self.write("Sources/SeatApp/.DS_Store", "ordinary file")
        self.assertEqual(self.check("content"), {"README.md"})
        marker = self.repo / "Sources/SeatApp/.DS_Store"
        marker.unlink()
        hidden = "Sources/SeatApp/.DS_Store/Hidden.swift"
        self.write(hidden, "source")
        self.assertEqual(self.check("full"), {"README.md", hidden})
        (self.repo / hidden).unlink()
        marker.rmdir()
        marker.symlink_to("View.swift")
        self.assertEqual(self.check("full"), {"README.md", "Sources/SeatApp/.DS_Store"})

    def test_path_names_are_not_shell_interpreted_or_silently_ignored(self):
        unusual = "website/space and newline\n--dash.html"
        self.write(unusual, "new")
        self.assertEqual(self.check("full"), {unusual})
        self.assertFalse(selection.is_content(unusual))

    def test_plan_is_explicit_does_not_execute_and_invalid_base_fails(self):
        self.write("README.md", "content")
        output = subprocess.check_output(["./scripts/test.sh", "--changed", "--plan"], cwd=self.repo, text=True)
        self.assertIn("PLAN ONLY (no tests executed): content", output)
        self.assertIn("native Swift/UI, physical Mac and release gates are not replaced", output)
        self.assertNotIn("swift test", output)
        bad = subprocess.run(["./scripts/test.sh", "--changed", "--base", "nonexistent", "--plan"], cwd=self.repo, capture_output=True)
        self.assertNotEqual(bad.returncode, 0)
        unexpected = subprocess.run(["./scripts/test.sh", "--unknown"], cwd=self.repo, capture_output=True)
        self.assertEqual(unexpected.returncode, 2)

    def test_execution_propagates_failed_first_command(self):
        with mock.patch.object(selection.subprocess, "run") as run, mock.patch("builtins.print"):
            selection.execute_commands(selection.CONTENT, self.repo, preview=True)
            run.assert_not_called()
            run.side_effect = subprocess.CalledProcessError(9, selection.CONTENT[0])
            with self.assertRaises(subprocess.CalledProcessError):
                selection.execute_commands(selection.CONTENT, self.repo)
            run.assert_called_once_with(selection.CONTENT[0], cwd=self.repo, check=True)

    def test_content_entry_runs_both_commands_and_stops_on_failure(self):
        self.write("README.md", "content")
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        fake_bin = Path(fixture.name)
        log = fake_bin / "commands.log"
        executable = fake_bin / "python3"
        executable.write_text("""#!/bin/sh
if [ "$1" = -B ] && [ "$2" = scripts/test_changes.py ]; then
  exec "$REAL_PYTHON" "$@"
fi
printf '%s\\n' "$*" >> "$COMMAND_LOG"
exit "${CHECK_EXIT_CODE:-0}"
""")
        executable.chmod(0o755)
        env = dict(os.environ, PATH=str(fake_bin) + os.pathsep + os.environ["PATH"],
                   COMMAND_LOG=str(log), REAL_PYTHON=sys.executable)
        run = subprocess.run(["./scripts/test.sh", "--changed", "--plan"], cwd=self.repo, env=env, capture_output=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(log.exists())
        run = subprocess.run(["./scripts/test.sh", "--changed"], cwd=self.repo, env=env, capture_output=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        expected = ["-B -m unittest discover -s tests -v",
                    "-B -m unittest discover -s scripts/integration -p test_*.py -v"]
        self.assertEqual(log.read_text().splitlines(), expected)
        log.write_text("")
        run = subprocess.run(["./scripts/test.sh", "--changed"], cwd=self.repo, capture_output=True,
                             env={**env, "CHECK_EXIT_CODE": "9"})
        self.assertEqual(run.returncode, 9)
        self.assertEqual(log.read_text().splitlines(), expected[:1])

    def test_no_argument_entry_still_executes_the_full_sequence(self):
        fake_bin = self.repo / "fake-bin"
        fake_bin.mkdir()
        log = self.repo / "commands.log"
        for command in ("swift", "python3"):
            executable = fake_bin / command
            executable.write_text('#!/bin/sh\nprintf "%s %s\\n" "${0##*/}" "$*" >> "$COMMAND_LOG"\n')
            executable.chmod(0o755)
        env = dict(os.environ, PATH=str(fake_bin) + os.pathsep + os.environ["PATH"], COMMAND_LOG=str(log))
        result = subprocess.run(["./scripts/test.sh"], cwd=self.repo, env=env)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(log.read_text().splitlines(), [
            "swift test --disable-sandbox",
            "python3 -m unittest discover -s tests -v",
            "python3 -m unittest discover -s scripts/integration -p test_*.py -v",
        ])


if __name__ == "__main__":
    unittest.main()
