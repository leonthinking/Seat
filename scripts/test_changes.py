"""Opt-in local regression plan; the normal test.sh always remains full."""
import argparse
import os
import re
from pathlib import Path
import shlex
import stat
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = "scripts/export-public-source.files"
FULL = (("./scripts/test.sh",),)
CONTENT = (
    ("python3", "-B", "-m", "unittest", "discover", "-s", "tests", "-v"),
    ("python3", "-B", "-m", "unittest", "discover", "-s", "scripts/integration", "-p", "test_*.py", "-v"),
)


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args])



def is_ignored_output(repo, name):
    """Recognize generated outputs without masking arbitrary ignored inputs."""
    parts = Path(name).parts
    if not parts:
        return False
    root = repo.resolve()
    path = root / name
    try:
        mode = path.lstat().st_mode
        if parts[0] in {".build", "build"} and len(parts) > 1:
            output = root / parts[0]
            # The known root must actually be a directory, not a redirected
            # symlink. Ordinary build files or internal resolved links are
            # safe; broken links, special files and external targets are not.
            if not stat.S_ISDIR(output.lstat().st_mode):
                return False
            resolved = path.resolve(strict=True)
            return resolved.is_relative_to(output) and (
                stat.S_ISREG(mode) or stat.S_ISLNK(mode)
            )
        # Never ignore an entire cache directory: it can contain source code
        # or other inputs. Only ordinary, non-executable cache files qualify.
        return (
            (("__pycache__" in parts[:-1] and path.suffix in {".pyc", ".pyo"})
             or parts[-1] == ".DS_Store")
            and stat.S_ISREG(mode)
            and not mode & 0o111
            and path.resolve(strict=True) == path
        )
    except (OSError, RuntimeError):
        return False


def changed(repo, base):
    """Return regular modified paths plus whether a narrower run is unsafe."""
    revision = git(repo, "rev-parse", "--verify", "--end-of-options", base + "^{commit}").strip().decode()
    # Both diffs are necessary: a staged edit may have been undone in the
    # working tree. Disabling rename detection retains both paths of a move.
    options = ("--raw", "-z", "--no-renames", "--no-ext-diff", revision, "--")
    paths = set()
    unsafe = False
    for extra in ((), ("--cached",)):
        entries = iter(git(repo, "diff", *extra, *options).split(b"\0"))
        for entry in entries:
            if not entry:
                continue
            old_mode, new_mode, _, _, status = entry.split()
            path = os.fsdecode(next(entries))
            paths.add(path)
            if not (status == b"M" and old_mode == b":100644" and new_mode == b"100644"):
                # Additions, deletion, rename pairs, type/mode changes and
                # unresolved merges require the full suite.
                unsafe = True
    untracked = {os.fsdecode(p) for p in git(repo, "ls-files", "--others", "--exclude-standard", "-z").split(b"\0") if p}
    paths.update(untracked)
    # Exclude only recognized build outputs and Python cache artifacts. Other
    # ignored paths might conceal inputs that the normal diff cannot show.
    ignored = set()
    for raw in git(repo, "ls-files", "--others", "--ignored", "--exclude-standard", "-z").split(b"\0"):
        if not raw:
            continue
        name = os.fsdecode(raw)
        if is_ignored_output(repo, name):
            continue
        ignored.add(name)
    paths.update(ignored)
    # A sparse/assume-unchanged index can conceal changes from diff.
    flags = git(repo, "ls-files", "-v", "-z").split(b"\0")
    if any(row and (row[:1].islower() or row[:1] == b"S") for row in flags):
        unsafe = True
    return revision, paths, unsafe or bool(untracked or ignored)


def is_content(path):
    if not re.fullmatch(r"[A-Za-z0-9_./-]+", path):
        return False
    return (path in {"README.md", "README.en.md"}
            or (path.startswith("docs/") and Path(path).suffix == ".md")
            or path.startswith("docs/screenshots/")
            or (path.startswith("website/") and Path(path).suffix in {".html", ".css", ".js", ".txt", ".xml", ".png", ".webp", ".jpg", ".svg"}))


def plan(repo, base):
    revision, paths, unsafe = changed(repo, base)
    if not paths or unsafe or not all(is_content(p) for p in paths):
        return "full", paths, FULL
    # Scope only content already reviewed and tracked in the chosen base.
    # A new or modified public manifest itself is never scoped.
    approved = set(git(repo, "show", revision + ":" + MANIFEST).decode().splitlines())
    if not paths <= approved:
        return "full", paths, FULL
    if not all((repo / p).is_file() and not (repo / p).is_symlink() for p in paths):
        return "full", paths, FULL
    return "content", paths, CONTENT


def execute_commands(commands, repo, preview=False):
    for command in commands:
        print(shlex.join(command), flush=True)
        if not preview:
            subprocess.run(command, cwd=repo, check=True)


def main():
    parser = argparse.ArgumentParser(prog="./scripts/test.sh --changed", description=__doc__)
    parser.add_argument("--base", default="HEAD", help="compare against a Git commit (default HEAD)")
    parser.add_argument("--plan", action="store_true", help="show commands without executing tests")
    args = parser.parse_args()
    try:
        scope, paths, commands = plan(ROOT, args.base)
        print(f"{'PLAN ONLY (no tests executed)' if args.plan else 'Local development checks'}: {scope} ({len(paths)} changed paths)", flush=True)
        if scope == "content":
            print("Content-only feedback; native Swift/UI, physical Mac and release gates are not replaced.", flush=True)
        execute_commands(commands, ROOT, preview=args.plan)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Development checks could not complete: {error}", file=sys.stderr)
        return getattr(error, "returncode", 1) or 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
