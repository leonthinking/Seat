#!/usr/bin/env python3
"""Publish Seat.app and local compatibility links under the build lock."""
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


def publish(candidate, directory, *, legacy_links=True):
    current = directory / "Seat.app"
    check_previous(current, "Seat")
    staging = candidate.parent
    aliases = []
    if legacy_links:
        for previous in ("SeatSix", "Theater"):
            legacy = directory / f"{previous}.app"
            if legacy.is_symlink():
                target = os.readlink(legacy)
                if target == current.name:
                    continue
                if previous != "Theater" or target != "SeatSix.app":
                    raise ValueError(f"Unexpected legacy app link: {legacy}")
            else:
                check_previous(legacy, previous)
            alias = staging / f"link-{legacy.name}"
            alias.symlink_to(current.name)
            (staging / f"replace-{legacy.name}").touch()
            aliases.append((legacy, alias))
    # The shell owns the staging directory and can recover even if this child
    # is terminated before Python gets to unwind the ExitStack.
    transaction = staging / "publishing"
    transaction.touch()
    with ExitStack() as rollback:
        if current.exists():
            previous = staging / f"previous-{current.name}"
            current.rename(previous)
            rollback.callback(previous.rename, current)
        candidate.rename(current)
        rollback.callback(current.rename, candidate)
        for legacy, alias in aliases:
            if os.path.lexists(legacy):
                previous = staging / f"previous-{legacy.name}"
                legacy.rename(previous)
                rollback.callback(previous.rename, legacy)
            alias.rename(legacy)
            rollback.callback(legacy.rename, alias)
        transaction.unlink()
        rollback.pop_all()


if __name__ == "__main__":
    try:
        publish(Path(sys.argv[1]), Path(sys.argv[2]), legacy_links="--public" not in sys.argv[3:])
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"Could not publish Seat: {error}")
