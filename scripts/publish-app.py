#!/usr/bin/env python3
"""Publish Seat.app under the build lock and retire old local launch links."""
from contextlib import ExitStack
import os
from pathlib import Path
import plistlib
import sys


def check_previous(path, executable):
    if not os.path.lexists(path):
        return
    if path.is_symlink() or not path.is_dir():
        raise ValueError(f"Refusing to replace unexpected build output: {path}")
    with (path / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    if (info.get("CFBundleIdentifier") != "com.theater.mac"
            or info.get("CFBundleExecutable") != executable
            or not (path / "Contents/MacOS" / executable).is_file()):
        raise ValueError(f"Refusing to replace an unrelated bundle: {path}")


def restore_backup(backup, destination):
    # The shell will retain and report any backups that cannot be restored.
    if not os.path.lexists(destination):
        backup.rename(destination)


def publish(candidate, directory, *, retire_legacy_links=True):
    current = directory / "Seat.app"
    check_previous(current, "Seat")
    staging = candidate.parent
    obsolete_links = []
    if retire_legacy_links:
        for previous in ("SeatSix", "Theater"):
            legacy = directory / f"{previous}.app"
            if not legacy.is_symlink():
                # A real older app can supply a signing identity. Leave it intact.
                check_previous(legacy, previous)
                continue
            target = os.readlink(legacy)
            if target != current.name and not (previous == "Theater" and target == "SeatSix.app"):
                raise ValueError(f"Unexpected legacy app link: {legacy}")
            obsolete_links.append((legacy, target))
    # The shell owns the staging directory and can recover even if this child
    # is terminated before Python gets to unwind the ExitStack.
    transaction = staging / "publishing"
    transaction.touch()
    with ExitStack() as rollback:
        if current.exists():
            previous = staging / f"previous-{current.name}"
            current.rename(previous)
            rollback.callback(restore_backup, previous, current)
        candidate.rename(current)
        rollback.callback(current.rename, candidate)
        for legacy, target in obsolete_links:
            backup = staging / f"previous-{legacy.name}"
            legacy.rename(backup)
            rollback.callback(restore_backup, backup, legacy)
            if not backup.is_symlink() or os.readlink(backup) != target:
                raise ValueError(f"Legacy link changed during publication: {legacy}")
        transaction.unlink()
        rollback.pop_all()


if __name__ == "__main__":
    try:
        publish(Path(sys.argv[1]), Path(sys.argv[2]), retire_legacy_links="--public" not in sys.argv[3:])
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"Could not publish Seat: {error}")
