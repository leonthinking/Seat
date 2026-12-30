#!/usr/bin/env python3
"""Run the complete public checkout on a physical Mac, or verify its GitHub status."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import time

CONTEXT = "Seat / physical Mac regression"
ROOT = Path(__file__).resolve().parents[1]


def output(*args):
    return subprocess.check_output(args, text=True, cwd=ROOT).strip()


def report(repository, commit):
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise SystemExit("Run the regression natively on an Apple Silicon Mac with accelerated OpenGL.")
    if output("git", "rev-parse", "HEAD") != commit or output("git", "status", "--porcelain"):
        raise SystemExit("Run from a clean checkout of the reviewed public commit.")
    if output("git", "remote", "get-url", "origin") not in {
        f"https://github.com/{repository}.git", f"git@github.com:{repository}.git"
    }:
        raise SystemExit("The checkout must belong to the target repository.")
    if output("gh", "api", "user", "--jq", ".login") != repository.split("/")[0]:
        raise SystemExit("Only the repository owner can attest to the full run.")
    if output("gh", "api", f"repos/{repository}/commits/{commit}", "--jq", ".sha") != commit:
        raise SystemExit("Unknown remote commit.")
    record_run(repository, commit)


def post_status(repository, commit, state, description):
    return output("gh", "api", "--method", "POST", f"repos/{repository}/statuses/{commit}",
                  "-f", f"state={state}", "-f", f"context={CONTEXT}",
                  "-f", f"description={description}", "--jq", ".id")


def record_run(repository, commit):
    pending = post_status(repository, commit, "pending", "Running full regression on macOS")

    def current():
        latest = owner_status(statuses_for(repository, commit), repository.split("/")[0])
        return latest and str(latest["id"]) == pending

    try:
        digest = run_suite(commit)
    except BaseException:
        if current():
            post_status(repository, commit, "failure", "Full regression failed or was interrupted")
        raise
    if not current():
        raise SystemExit("Regression superseded. Refusing to overwrite a newer result.")
    post_status(repository, commit, "success", f"Full regression passed; log SHA-256 {digest}")


def playback_environment(sdk=None):
    env = os.environ.copy()
    for name in ("SEATSIX_DECODER_PREFIX", "SEAT_EXPECTED_SDK", "SEATSIX_SYSTEM_PLAYER"):
        env.pop(name, None)
    if sdk is not None:
        env.update(SEATSIX_DECODER_PREFIX=str(sdk), SEAT_EXPECTED_SDK=str(sdk))
    return env


def run_suite(commit):
    with tempfile.TemporaryDirectory() as temp:
        checkout = Path(temp) / "checkout"
        subprocess.run(["git", "clone", "--no-local", "--no-checkout", str(ROOT), checkout], check=True)
        subprocess.run(["git", "checkout", "--detach", commit], cwd=checkout, check=True)
        def execute(command, env=None):
            run = subprocess.run(command, cwd=checkout, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT)
            sys.stdout.buffer.write(run.stdout)
            sys.stdout.buffer.flush()
            run.check_returncode()
            return run.stdout

        log = execute(["./scripts/test.sh"], playback_environment())
        validate_log(log)
        check_swift(log, (), playback_environment(), cwd=checkout)
        sdk = Path(temp) / "sdk"
        cache = ROOT / ".runtime/decoder-download"
        log += execute([sys.executable, "scripts/prepare-decoder.py", sdk, "--cache", cache])
        playback = execute(["swift", "test", "--disable-sandbox", "--scratch-path", Path(temp) / "build-sdk",
                            "-Xlinker", "-rpath", "-Xlinker", sdk / "lib", "--filter",
                            r"SeatPlaybackTests\.|testShortFixtureSeekStillMeasuresDecodedAudioAndVideo"],
                           playback_environment(sdk))
        validate_sdk_log(playback)
        log += playback
        if subprocess.check_output(["git", "status", "--porcelain"], cwd=checkout):
            raise SystemExit("Tests modified the checkout.")
        if subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=checkout, text=True).strip() != commit:
            raise SystemExit("Checkout changed during tests.")
        return hashlib.sha256(log).hexdigest()


def reject_skips(log):
    # XCTest and unittest can exit successfully with skips. Node's spec and
    # TAP reporters also count TODO items separately from failures.
    skipped = (r"\b[1-9]\d* (?:tests? )?skipped\b|\bskipped=[1-9]|\.\.\. skipped "
               r"|^Test Case '.+' skipped\b|^(?:ℹ|#) (?:skipped|todo) [1-9]\d*\b")
    if re.search(skipped.encode(), log, re.M):
        raise ValueError("A skipped test cannot be counted as a pass.")


def check_swift(log, selectors, env, cwd=None):
    # SwiftPM can exit zero when no test matches. Check every requested method
    # or suite, including newly added tests, against the build we actually ran.
    manifest = set(subprocess.check_output(
        ["swift", "test", "--disable-sandbox", "list", "--skip-build"], cwd=cwd, env=env, text=True
    ).splitlines())
    expected = set()
    for selector in selectors:
        if selector.endswith(("/", ".")):
            matches = {test for test in manifest if test.startswith(selector)}
        else:
            matches = {selector} & manifest
        if not matches:
            raise ValueError(f"No Swift tests found for {selector}")
        expected.update(matches)
    if not selectors:
        expected = manifest
    passed = {f"{suite}/{method}" for suite, method in re.findall(
        r"Test Case '-\[([^\s]+) ([^\]]+)\]' passed", log.decode(errors="replace")
    )}
    if not expected or expected - passed:
        missing = ", ".join(sorted(expected - passed)[:5])
        raise ValueError(f"Incomplete Swift run. Missing {len(expected - passed)} tests. {missing}")
    return len(expected)


def validate_sdk_log(log):
    reject_skips(log)
    if b"SEAT_RELEASE_SDK_VERIFIED" not in log.splitlines():
        raise ValueError("Release libmpv was not verified in the test process.")
    for name in (b"testSixtyFPSVideoRendersBeyondThirtyFPSAndFramesChange",
                 b"testShortFixtureSeekStillMeasuresDecodedAudioAndVideo",
                 b"testMKVHEVC10BitAndAC3ActuallyDecodeAndSeek",
                 b"testOutputMuteSurvivesTrackReplacementReloadAndRapidChanges"):
        if b" " + name + b"]' passed" not in log:
            raise ValueError(f"Missing release SDK regression: {name.decode()}")


def validate_log(log):
    if not re.search(rb"Executed [1-9]\d* tests?, with 0 failures", log):
        raise ValueError("Missing XCTest result.")
    if not re.search(rb"MediaAdjustmentTests testDisplayRatioFollowsDecodedPixelAspectRotationAndReplacedMedia\]' passed", log):
        raise ValueError("Missing accelerated playback test.")
    if len(re.findall(rb"^Ran [1-9]\d* tests? in ", log, re.M)) < 2:
        raise ValueError("Missing Python or integration test results.")
    reject_skips(log)


def statuses_for(repository, commit):
    return json.loads(output("gh", "api", f"repos/{repository}/commits/{commit}/statuses?per_page=100"))


def owner_status(statuses, owner):
    # GitHub returns statuses newest first. A later failure supersedes older passes.
    for status in statuses:
        if status["context"] == CONTEXT and (status.get("creator") or {}).get("login") == owner:
            return status
    return None


def verified_status(statuses, owner):
    status = owner_status(statuses, owner)
    return bool(status and status["state"] == "success" and re.fullmatch(
        r"Full regression passed; log SHA-256 [0-9a-f]{64}", status.get("description") or ""))


def verify(repository, commit):
    owner = repository.split("/")[0]
    for _ in range(80):
        statuses = statuses_for(repository, commit)
        if verified_status(statuses, owner):
            print(f"Verified full regression for {repository}@{commit} by {owner}.")
            return
        time.sleep(20)
    raise SystemExit(f"Missing owner-verified physical Mac regression for {commit}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["report", "verify"])
    parser.add_argument("repository")
    parser.add_argument("commit")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit) or not re.fullmatch(r"[\w.-]+/[\w.-]+", args.repository):
        parser.error("Expected owner/repository and a full commit SHA.")
    if args.action == "report":
        report(args.repository, args.commit)
    else:
        verify(args.repository, args.commit)
