#!/usr/bin/env python3
"""Select bounded fixture-only iPad retry evidence after a successful UI-test step."""

import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys


ROOT = Path(__file__).resolve().parent.parent
RESULTS = runpy.run_path(str(ROOT / "scripts/ui-test-results.py"))
MAX_BUNDLE_BYTES = 100 * 1024 * 1024
MAX_TESTS = 20
MAX_ISSUES = 5
MAX_MESSAGE = 16_000


def read_results(bundle):
    result = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--schema-version", "0.5.0",
         "--path", str(bundle), "--compact"],
        capture_output=True, text=True, check=True, timeout=120,
    )
    return json.loads(result.stdout)


def test_nodes(report):
    def visit(node, path):
        kind = node["nodeType"]
        if kind == "Test Case":
            yield "/".join([*path, node["name"]]), node
            return
        inner = [*path, node["name"]] if kind in (*RESULTS["BUNDLES"], "Test Suite") else path
        for child in node["children"]:
            yield from visit(child, inner)

    for node in report["testNodes"]:
        yield from visit(node, [])


def inspect(first, retried=None):
    """Validate successful results and find retries without mistaking synthetic issues for retries."""
    cases = RESULTS["test_cases"](first, diagnostic_retry=True)
    diagnostic = RESULTS["DIAGNOSTIC_TEST"]
    if diagnostic not in cases:
        raise ValueError("The iPad diagnostic test has no result")
    failed = [name for name, result in cases.items() if result == "Failed"]
    invalid = [name for name, result in cases.items() if result not in RESULTS["RESULTS"]]
    if invalid:
        raise ValueError(f"Unverified diagnostic result: {invalid}")
    if retried is not None:
        RESULTS["verify_passed"](retried, [name[:-2] for name in failed])
    elif failed:
        raise ValueError(f"xcodebuild succeeded but its result bundle reports failed tests: {failed}")
    if cases[diagnostic] not in ("Passed", "Failed"):
        raise ValueError(f"The iPad diagnostic test did not pass: {cases[diagnostic]}")

    repeated = []
    for name, node in test_nodes(first):
        children = node.get("children", [])
        if not isinstance(children, list) or not all(isinstance(child, dict) for child in children):
            raise ValueError(f"Unreadable test children: {name}")
        if any(child.get("nodeType") not in ("Repetition", "Expected Failure", "Runtime Warning", "Failure Message")
               or (child.get("nodeType") != "Repetition" and child.get("children")) for child in children):
            raise ValueError(f"Unrecognized test child: {name}")
        repetitions = [child for child in children if child.get("nodeType") == "Repetition"]
        if repetitions:
            if ([child.get("name") for child in repetitions] != ["First Run", "Retry 1"]
                    or repetitions[0].get("result") != "Failed"
                    or repetitions[1].get("result") not in RESULTS["RESULTS"]):
                raise ValueError(f"Unrecognized repetition shape: {name}")
            if node.get("result") == "Passed" and repetitions[1].get("result") != "Passed":
                raise ValueError(f"A failed or skipped repetition was reported as passed: {name}")
            repeated.append(name)
        elif re.search(r"\bretr(?:y|ies|ied)\b", str(node.get("details", "")), re.IGNORECASE) and retried is None:
            raise ValueError(f"Retry details without repetitions: {name}")
        if node.get("result") == "Passed" and any(child.get("nodeType") == "Failure Message" for child in children):
            raise ValueError(f"A failed test was reported as passed: {name}")
    return repeated, failed


def bundle_size(path):
    def failed(error):
        raise error

    if path.is_symlink() or not path.is_dir():
        raise ValueError(f"Not a result bundle directory: {path}")
    total = 0
    for directory, directories, files in os.walk(path, onerror=failed):
        if any(os.path.islink(os.path.join(directory, name)) for name in directories + files):
            raise ValueError("Result bundle contains a symbolic link")
        total += sum(os.lstat(os.path.join(directory, name)).st_size for name in files)
    return total


def summary(report, names):
    """Keep bounded failure messages if the original bundle is too large to upload."""
    def issues(node):
        if node.get("nodeType") == "Failure Message":
            yield str(node.get("name", ""))[:MAX_MESSAGE]
        for child in node.get("children", []):
            yield from issues(child)

    found = [{"test": name, "issues": list(issues(node))[:MAX_ISSUES]}
             for name, node in test_nodes(report) if name in names]
    return {"note": "The original bundle exceeded 100 MiB; attachments are unavailable and messages may be truncated.",
            "tests": found[:MAX_TESTS], "omittedTests": max(0, len(found) - MAX_TESTS)}


def main():
    root = Path(".build/ui-tests")
    first_bundle = root / "first.xcresult"
    first = read_results(first_bundle)
    retry_bundle = root / "retried.xcresult"
    retried = read_results(retry_bundle) if retry_bundle.is_dir() else None
    repeated, failed = inspect(first, retried)
    if not repeated and retried is None:
        print("No iPad UI test retry; no retry artifact.")
        return

    path = first_bundle
    if bundle_size(first_bundle) > MAX_BUNDLE_BYTES:
        print("::warning::iPad retry bundle exceeds 100 MiB; uploading bounded failure messages without attachments.")
        path = Path(".build/ui-retry-evidence/summary.json")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(summary(first, set(repeated + failed)), ensure_ascii=True))
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        out.write(f"upload=true\npath={path}\n")
    print(f"iPad UI retry evidence: {path}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError) as error:
        print(f"error: iPad retry evidence unavailable: {error}", file=sys.stderr)
        sys.exit(1)
