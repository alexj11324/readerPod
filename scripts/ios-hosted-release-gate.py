#!/usr/bin/env python3
"""Fail-closed authority and crash evidence for the owner-only hosted TestFlight job."""
import datetime as dt
import json
import os
import re
import subprocess
import sys
from decimal import Decimal, InvalidOperation
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPOSITORY = "alexj11324/readerPod"
IOS = "ios-ci.yml"
REQUIRED_IOS_JOBS = {
    "Detect iOS Changes", "SwiftUI Layout-Stability & Architecture Guard",
    "ReaderPodCore Swift Package Tests (TSan)",
    "Build ReaderPodApp & RuntimeAPI Test Bundle (iOS Simulator)",
    "Run App Unit Tests (Fast-Fail)", "iOS Core & Build Gate",
    *(f"Run RuntimeAPI UI Tests ({s})" for s in (
        "feature-ui", "acceptance-ui", "layout-stability-ui", "accessibility-fuzz-ui")),
}
SHA = re.compile(r"[0-9a-f]{40}")
UTC = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z")
VERSION = re.compile(r"(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}")
BUILD = re.compile(r"[1-9][0-9]{0,17}")


class Hold(ValueError):
    pass


def require(ok, message):
    if not ok:
        raise Hold(message)


def requested_release(env):
    version = env.get("RELEASE_MARKETING_VERSION", "")
    build = env.get("RELEASE_BUILD_NUMBER", "")
    require(VERSION.fullmatch(version), "missing or invalid explicit marketing version")
    require(BUILD.fullmatch(build), "missing or invalid explicit build number")
    return version, build


def context(env):
    sha = env.get("RELEASE_SHA", "")
    require(env.get("GITHUB_REPOSITORY") == REPOSITORY, "not canonical repository")
    require(env.get("GITHUB_EVENT_NAME") == "workflow_dispatch", "not a manual dispatch")
    require(env.get("GITHUB_REF") == "refs/heads/main", "not main")
    require(re.fullmatch(r"[1-9][0-9]*", env.get("RELEASE_OWNER_ID", ""))
            and env.get("RELEASE_ACTOR_ID") == env["RELEASE_OWNER_ID"], "not repository owner")
    require(env.get("GITHUB_ACTOR") and env["GITHUB_ACTOR"] == env.get("GITHUB_TRIGGERING_ACTOR"), "different triggering actor")
    require(env.get("GITHUB_RUN_ATTEMPT") == "1", "reruns require fresh owner dispatch")
    require(SHA.fullmatch(sha) and sha == env.get("GITHUB_SHA"), "requested SHA is not workflow SHA")
    require(env.get("SIGNING_ASSETS_APPROVED") == "true", "owner automatic signing asset approval missing")
    requested_release(env)
    run_id = env.get("IOS_CI_RUN_ID", "")
    require(re.fullmatch(r"[1-9][0-9]{0,19}", run_id), "invalid iOS CI run ID")
    return sha, int(run_id)


def crash_evidence(env, now):
    checked = env.get("CRASH_CHECKED_AT_UTC", "")
    require(UTC.fullmatch(checked), "missing or invalid UTC crash evidence time")
    try:
        age = now - dt.datetime.strptime(checked, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
        rate = Decimal(env.get("CRASH_FREE_RATE", ""))
    except (ValueError, InvalidOperation) as exc:
        raise Hold("invalid crash evidence") from exc
    require(dt.timedelta(0) <= age <= dt.timedelta(hours=2), "stale or future crash evidence")
    require(rate.is_finite() and Decimal("99.8") <= rate <= 100, "unmeasured or below-threshold crash evidence")
    require(env.get("CRASH_EVIDENCE_CONFIRMED") == "true", "owner verified production 24h crash evidence missing")
    # No manual bypass: the existing shared gate owns threshold evaluation.
    return str(rate), checked


def credential_input(env):
    require(re.fullmatch(r"[A-Z0-9]{10}", env.get("ASC_KEY_ID", "")), "missing/invalid ASC team key ID")
    require(re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}",
                         env.get("ASC_ISSUER_ID", "")), "missing/invalid ASC team issuer ID")
    key = env.get("ASC_TEAM_PRIVATE_KEY_P8", "")
    require(key.startswith("-----BEGIN PRIVATE KEY-----\n") and key.rstrip().endswith("-----END PRIVATE KEY-----"),
            "missing/invalid ASC team private key format")
    for field, prefix in (("READERPOD_PROD_CLERK_PUBLISHABLE_KEY", "pk_live_"),
                          ("READERPOD_PROD_POSTHOG_PROJECT_TOKEN", "phc_"),
                          ("READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY", "appl_")):
        value = env.get(field, "")
        require(value.startswith(prefix) and len(value) > len(prefix)
                and not re.search(r"placeholder|pk_test_|sk_live_|sk_test_|preview", value, re.I)
                and not any(ch.isspace() for ch in value), "missing/invalid production client field: " + field)
    return key.rstrip() + "\n"


def valid_run(run, sha, workflow):
    return (run.get("head_sha") == sha and run.get("path") == ".github/workflows/" + workflow
            and run.get("head_branch") == "main" and run.get("event") == "push"
            and run.get("status") == "completed" and run.get("conclusion") == "success")


def protected_environment(fetch, owner_id):
    env_path = "environments/ios-app-store-release"
    actual = fetch(env_path)
    require(actual.get("name") == "ios-app-store-release" and actual.get("can_admins_bypass") is False,
            "dedicated release environment missing or allows admin bypass")
    require(actual.get("deployment_branch_policy") == {"protected_branches": False, "custom_branch_policies": True},
            "dedicated release environment branch policy drift")
    rules = actual.get("protection_rules")
    require(isinstance(rules, list) and sorted(r.get("type", "") for r in rules) == ["branch_policy", "required_reviewers"],
            "dedicated release environment protection rules drift")
    rule = next(r for r in rules if r["type"] == "required_reviewers")
    reviewers = rule.get("reviewers")
    require(rule.get("prevent_self_review") is False and isinstance(reviewers, list) and len(reviewers) == 1,
            "dedicated release environment owner-review policy drift")
    reviewer = reviewers[0]
    require(reviewer.get("type") == "User" and reviewer.get("reviewer", {}).get("id") == int(owner_id),
            "dedicated release environment reviewer is not the approved owner")
    branches = fetch(env_path + "/deployment-branch-policies?per_page=100")
    policies = branches.get("branch_policies")
    require(branches.get("total_count") == 1 and isinstance(policies, list) and len(policies) == 1
            and policies[0].get("name") == "main" and policies[0].get("type") == "branch",
            "dedicated release environment must have exactly one main branch and no tags")


def authority(fetch, env, checkout_sha, now):
    sha, run_id = context(env)
    require(checkout_sha == sha, "checkout SHA mismatch")
    require(fetch("git/ref/heads/main").get("object", {}).get("sha") == sha, "current main SHA mismatch")
    rate, checked = crash_evidence(env, now)
    protected_environment(fetch, env["RELEASE_OWNER_ID"])
    for workflow in (IOS, "sdd-governance-check.yml", "security-ci.yml"):
        runs = fetch(f"actions/workflows/{workflow}/runs?head_sha={sha}&event=push&per_page=100").get("workflow_runs")
        require(isinstance(runs, list) and runs, f"required exact main workflow missing: {workflow}")
        # GitHub returns runs newest first. Do not pass via an older successful run
        # while a newer exact run is incomplete or failed.
        run = runs[0]
        require(valid_run(run, sha, workflow), f"required latest exact main workflow not successful: {workflow}")
        if workflow == IOS:
            require(run.get("id") == run_id, "selected iOS run is not latest exact main run")
            attempt = run.get("run_attempt")
            require(type(attempt) is int and attempt > 0, "invalid iOS run attempt")
            jobs = fetch(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100").get("jobs")
            require(isinstance(jobs, list), "missing iOS job results")
            for name in REQUIRED_IOS_JOBS:
                matches = [job for job in jobs if job.get("name") == name]
                require(len(matches) == 1 and matches[0].get("status") == "completed"
                        and matches[0].get("conclusion") == "success", "required native job not successful: " + name)
    # Backend/web main workflows are deliberately path-filtered. Absence is
    # allowed for iOS-only changes, but a present exact mixed-commit run may
    # not be ignored, superseded by old success, or trigger new deployment.
    for workflow in ("backend-ci.yml", "web-ci.yml"):
        runs = fetch(f"actions/workflows/{workflow}/runs?head_sha={sha}&event=push&per_page=100").get("workflow_runs")
        require(isinstance(runs, list), f"optional scope workflow evidence unavailable: {workflow}")
        if runs:
            require(valid_run(runs[0], sha, workflow), f"present exact scope workflow not successful: {workflow}")
    return sha, run_id, rate, checked


def validated_summary(text, sha, version, build):
    require("[audit] PASS: All 14 Release Archive Safety Audit checks passed." in text,
            "missing archive audit receipt")
    summary = text.rsplit("ReaderPod TestFlight Release Summary", 1)
    require(len(summary) == 2, "missing verified release summary")
    def value(pattern):
        matches = re.findall(pattern, summary[1], flags=re.M)
        require(len(matches) == 1, "malformed verified release summary")
        return matches[0]
    require(value(r"^Commit SHA\s+: ([a-f0-9]{40})$") == sha, "verified build SHA mismatch")
    observed = value(r"^Version \(Build\)\s+: ([0-9]+(?:\.[0-9]+){1,2} \([1-9][0-9]*\))$")
    require(observed == f"{version} ({build})", "verified marketing version/build mismatch")
    app = value(r"^App Store Connect ID\s+: (6844244508)$")
    asc_build = value(r"^ASC Build ID\s+: ([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$")
    value(r"^Processing State\s+: (VALID)$")
    value(r"^Internal Build State\s+: (IN_BETA_TESTING)$")
    return app, asc_build


def fetch_api(path):
    try:
        out = subprocess.run(["gh", "api", "repos/" + REPOSITORY + "/" + path], cwd=ROOT,
                             check=True, capture_output=True, timeout=30)
        return json.loads(out.stdout)
    except (subprocess.SubprocessError, ValueError) as exc:
        raise Hold("GitHub required evidence unavailable") from exc


def main():
    try:
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        sha, run_id, rate, checked = authority(fetch_api, os.environ, head, dt.datetime.now(dt.timezone.utc))
        # The provided rate is explicitly an owner-verified 24h production measurement, not a CI estimate.
        subprocess.run(["bash", str(ROOT / "scripts/release-crash-gate.sh"), "--min-rate", "99.8",
                        "--lookback-hours", "24", "--crash-free-rate", rate], check=True, cwd=ROOT)
        version, build = requested_release(os.environ)
        print(f"PASS: exact current main {sha}; dedicated owner/main environment protection verified; requested ReaderPod {version} ({build}); native CI run {run_id}; 24h crash evidence checked {checked} (floor 99.8%).")
    except (Hold, subprocess.SubprocessError, KeyError, TypeError) as exc:
        print("HOLD: " + (str(exc) if isinstance(exc, Hold) else "required release evidence invalid or unavailable"), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
