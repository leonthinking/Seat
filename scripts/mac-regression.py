#!/usr/bin/env python3
"""Run or verify a physical Mac regression and check evidence for a merged PR."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

CONTEXT = "Seat / physical Mac regression"
ROOT = Path(__file__).resolve().parents[1]
SDK_BOUNDARY = b"\nSEAT_RELEASE_SDK_BEGIN_V1\n"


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


def proof_header(commit):
    """Bind the ordinary lane to this Mac session without printing local identifiers."""
    env = playback_environment()
    prefix = Path(env.get("HOMEBREW_PREFIX", "/opt/homebrew"))
    tools = [sys.executable, "/usr/bin/python3",
             *(shutil.which(name) for name in ("python3", "swift", "ffmpeg", "ffprobe", "mpv")),
             prefix / "opt/mpv/lib/libmpv.dylib",
             *sorted((prefix / "opt/mpv/include/mpv").glob("*.h"))]
    try:
        session = output("/usr/sbin/sysctl", "-n", "kern.bootsessionuuid")
        if not session or not all(tools):
            return b""
        runtime = [commit, session, platform.release(), platform.machine(), sys.version,
                   output("swift", "--version"), output("xcrun", "--show-sdk-build-version"),
                   {key: value for key, value in env.items()
                    if key.startswith(("LC_", "DYLD_", "SEATSIX_", "SWIFTFLAGS", "XCTest"))
                    or key in ("DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS", "PYTHONPATH", "PYTHONHOME",
                               "PYTHONOPTIMIZE", "LANG", "TZ", "HOMEBREW_PREFIX",
                               "CPATH", "C_INCLUDE_PATH", "LIBRARY_PATH")}]
        for tool in tools:
            path = Path(tool).resolve(strict=True)
            runtime.append([str(path), path.stat().st_mtime_ns, path.stat().st_size])
    except (OSError, subprocess.CalledProcessError):
        # A missing fingerprint prevents reuse, never the original regression.
        return b""
    digest = hashlib.sha256(json.dumps(runtime, sort_keys=True).encode()).hexdigest()
    return f"SEAT_FULL_V1 {commit} {digest}\n".encode()


def run_suite(commit):
    with tempfile.TemporaryDirectory() as temp:
        checkout = Path(temp) / "checkout"
        subprocess.run(["git", "clone", "--no-local", "--no-checkout", str(ROOT), checkout], check=True)
        subprocess.run(["git", "checkout", "--detach", commit], cwd=checkout, check=True)
        def emit(data):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            return data

        def execute(command, env=None):
            run = subprocess.run(command, cwd=checkout, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT)
            emit(run.stdout)
            run.check_returncode()
            return run.stdout

        header = emit(proof_header(commit))
        normal = execute(["./scripts/test.sh"], playback_environment())
        validate_log(normal)
        check_swift(normal, (), playback_environment(), cwd=checkout)
        if header and header != proof_header(commit):
            raise SystemExit("Runtime changed during regression.")
        log = header + normal + emit(SDK_BOUNDARY)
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


class MissingEvidence(ValueError):
    """The main push needs its own run."""


def require(condition, reason):
    if not condition:
        raise MissingEvidence(reason)


def api(repository, path):
    return json.loads(output("gh", "api", f"repos/{repository}/{path}"))


def merge_tree(repository, sha, parents):
    commit = api(repository, f"git/commits/{sha}")
    require(commit["sha"] == sha and [p["sha"] for p in commit["parents"]] == parents,
            "The merge does not have the reviewed base and head in order.")
    tree = commit["tree"]["sha"]
    require(re.fullmatch("[0-9a-f]{40}", tree), "Missing Git tree.")
    return tree


def timestamp(value):
    return time.strptime(value, "%Y-%m-%dT%H:%M:%SZ")


def tested_candidate(repository, number, head, merged_at):
    # Require the newest PR run. If an older run was subsequently retried,
    # do not choose between conflicting histories. Within a single run a
    # retry of failed jobs can legitimately retain earlier successes.
    history = api(repository, f"actions/workflows/ci.yml/runs?head_sha={head}&event=pull_request&per_page=100")
    runs = history["workflow_runs"]
    require(0 < len(runs) == history["total_count"], "Incomplete PR workflow history.")
    run = max(runs, key=lambda item: item["run_number"])
    require(all(other is run or (other["status"] == "completed"
                                and timestamp(other["updated_at"]) < timestamp(run["updated_at"]))
                for other in runs), "Conflicting PR workflow runs.")
    run_id = run["id"]
    require(isinstance(run_id, int) and run["repository"]["full_name"] == repository
            and run["path"] == ".github/workflows/ci.yml" and run["event"] == "pull_request"
            and run["head_sha"] == head and run["status"] == "completed" and run["conclusion"] == "success",
            "No successful PR workflow for the merged head.")
    batch = api(repository, f"actions/runs/{run_id}/jobs?filter=latest&per_page=100")
    jobs = batch["jobs"]
    require(batch["total_count"] == len(jobs), "Incomplete PR job history.")
    required = {"hosted-regression", "system-player", "physical-mac", "pr-full-regression"}
    checks = [job for job in jobs if job["name"] in required]
    require(len(checks) == len(required) and {job["name"] for job in checks} == required
            and all(job["run_id"] == run_id and job["head_sha"] == head
                    and job["status"] == "completed" and job["conclusion"] == "success"
                    and timestamp(job["completed_at"]) <= merged_at for job in checks),
            "Missing, unsuccessful or late PR checks.")
    physical = next(job for job in checks if job["name"] == "physical-mac")
    pattern = rf"Verify physical Mac refs/pull/{number}/merge at ([0-9a-f]{{40}})"
    matches = [m.group(1) for step in physical["steps"] if step["conclusion"] == "success"
               and (m := re.fullmatch(pattern, step["name"]))]
    require(len(matches) == 1, "Missing or ambiguous PR merge candidate.")
    return matches[0], run_id, timestamp(physical["completed_at"])


def merged_evidence(repository, commit, before):
    # The PR's merge_commit_sha now points at the landed commit. Its temporary
    # candidate is recorded by the verifier, not by the branch head.
    pr, = api(repository, f"commits/{commit}/pulls")
    number, head = pr["number"], pr["head"]["sha"]
    require(isinstance(number, int) and pr["state"] == "closed" and pr["merge_commit_sha"] == commit
            and pr["base"]["repo"]["full_name"] == repository and pr["base"]["ref"] == "main"
            and pr["base"]["sha"] == before and re.fullmatch("[0-9a-f]{40}", head),
            "This push is not the reviewed PR merge into main.")
    parents = [before, head]
    tree = merge_tree(repository, commit, parents)
    candidate, run_id, checked_at = tested_candidate(repository, number, head, timestamp(pr["merged_at"]))
    require(candidate not in parents and merge_tree(repository, candidate, parents) == tree,
            "The tested candidate and main have different contents.")

    owner = repository.split("/")[0]
    statuses = statuses_for(repository, candidate)
    report = owner_status(statuses, owner)
    require(verified_status(statuses, owner) and timestamp(report["created_at"]) <= checked_at,
            "The original owner report is missing or has been superseded.")
    if candidate != commit:
        target = statuses_for(repository, commit)
        require(isinstance(target, list) and len(target) < 100 and owner_status(target, owner) is None,
                "The landed commit already has a separate Mac run or incomplete status history.")
    digest = report["description"].split()[-1]
    return (f"Reused PR #{number} regression for `{commit}` from "
            f"[run {run_id}](https://github.com/{repository}/actions/runs/{run_id}).\n\n"
            f"Tested candidate `{candidate}` · Git tree `{tree}` · Mac log SHA-256 `{digest}`")


def reuse_merge(repository, commit):
    """Only a main push may opt out of the second run. Never publish a copied status."""
    try:
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
        require(os.environ["GITHUB_EVENT_NAME"] == "push" and os.environ["GITHUB_RUN_ATTEMPT"] == "1"
                and os.environ["GITHUB_REF"] == event["ref"] == "refs/heads/main"
                and event["repository"]["full_name"] == repository and event["after"] == commit
                and event["forced"] is False and re.fullmatch("[0-9a-f]{40}", event["before"]),
                "Only an initial, unforced main push can reuse results.")
        summary = merged_evidence(repository, commit, event["before"])
    except MissingEvidence as error:
        summary = f"Full regression required. {error}"
    except (OSError, subprocess.CalledProcessError, KeyError, TypeError, ValueError, AttributeError):
        summary = "Full regression required. GitHub evidence is unavailable or incomplete."
    else:
        with open(os.environ["GITHUB_OUTPUT"], "a") as result:
            print("reused=true", file=result)
    print(summary)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as job:
        print(summary, file=job)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["report", "verify", "reuse-merge"])
    parser.add_argument("repository")
    parser.add_argument("commit")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit) or not re.fullmatch(r"[\w.-]+/[\w.-]+", args.repository):
        parser.error("Expected owner/repository and a full commit SHA.")
    if args.action == "report":
        report(args.repository, args.commit)
    elif args.action == "reuse-merge":
        reuse_merge(args.repository, args.commit)
    else:
        verify(args.repository, args.commit)
