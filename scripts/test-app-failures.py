#!/usr/bin/env python3
"""Reports why `mise run test:app` failed in CI (ci.yml), from its result bundle (#856).

  test-app-failures.py BUNDLE OUT

Reads BUNDLE with `xcrun xcresulttool get test-results tests --schema-version 0.5.0` (Xcode
27.2) into OUT/tests.json, and writes each failed test's recorded issues (its "Failure Message"
nodes, including those of Swift Testing arguments and repetitions) to OUT/failures.md, the log
and $GITHUB_STEP_SUMMARY. BUNDLE moves into OUT only if it's at most MAX_BUNDLE_BYTES, so the
uploaded artifact stays bounded; tests.json and failures.md are always there. It exits 0 even if
it can't read BUNDLE (it warns instead), because the step that ran the tests has already failed.
"""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


MAX_BUNDLE_BYTES = 100 * 1024 * 1024
MAX_TESTS = 50
MAX_MESSAGE = 4000
# Containers whose names make up a test's identifier; the test plan's is the scheme's.
CONTAINERS = ("Unit test bundle", "UI test bundle", "Test Suite")


def failures(report):
    """[(identifier, [message])] for each failed test case, then for failures outside one."""
    found = []

    def messages(node):
        if node.get("nodeType") == "Failure Message":
            yield node.get("name", "")
        for child in node.get("children", []):
            yield from messages(child)

    def visit(node, path):
        kind, name = node.get("nodeType"), node.get("name", "")
        if kind == "Test Case":
            if node.get("result") == "Failed":
                found.append(("/".join([*path, name]), list(messages(node)) or ["(no issue recorded)"]))
            return
        if kind == "Failure Message":
            found.append(("/".join(path) or "(test plan)", [name]))
            return
        inner = [*path, name] if kind in CONTAINERS else path
        for child in node.get("children", []):
            visit(child, inner)

    for node in report.get("testNodes", []):
        visit(node, [])
    return found


def fenced(text):
    """`text` in a Markdown code block whose fence no run of backticks in it closes."""
    longest = max((len(run) for run in re.findall(r"`+", text)), default=0)
    fence = "`" * max(3, longest + 1)
    return f"{fence}text\n{text}\n{fence}\n"


def markdown(found):
    if not found:
        return ("## App test failures\n\nThe result bundle records no failed test or issue, so the "
                "run failed for another reason; see the step's log.\n")
    lines = [f"## App test failures ({len(found)})\n"]
    for identifier, issues in found[:MAX_TESTS]:
        lines.append(f"\n### `{identifier}`\n\n")
        for issue in issues:
            if len(issue) > MAX_MESSAGE:
                issue = issue[:MAX_MESSAGE] + f"\n… ({len(issue) - MAX_MESSAGE} more characters)"
            lines.append(fenced(issue))
    if len(found) > MAX_TESTS:
        lines.append(f"\n… and {len(found) - MAX_TESTS} more; see tests.json in the artifact.\n")
    return "".join(lines)


def size(path):
    total = 0
    for directory, _, files in os.walk(path):
        total += sum(os.lstat(os.path.join(directory, name)).st_size for name in files)
    return total


def report_to(text):
    print(text, end="")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as out:
            out.write(text)


def main(args):
    if len(args) != 2:
        print("Usage: test-app-failures.py BUNDLE OUT", file=sys.stderr)
        return 2
    bundle, out = Path(args[0]), Path(args[1])
    out.mkdir(parents=True, exist_ok=True)
    if not bundle.is_dir():
        report_to(f"## App test failures\n\nNo result bundle at `{bundle}`: test:app stopped before "
                  "testing, for example in the build; see its log.\n")
        return 0
    result = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--schema-version",
                             "0.5.0", "--path", str(bundle), "--compact"], capture_output=True, text=True)
    text = None
    if result.returncode == 0:
        (out / "tests.json").write_text(result.stdout)
        try:
            text = markdown(failures(json.loads(result.stdout)))
        except (ValueError, AttributeError, TypeError) as error:
            print(f"::warning::Couldn't read {bundle}'s tests: {error}")
    else:
        print(f"::warning::xcresulttool couldn't read {bundle}: {result.stderr.strip()}")
    if text is None:
        text = f"## App test failures\n\nCouldn't read the tests in `{bundle}`; see the step's log.\n"
    bytes_ = size(bundle)
    if bytes_ <= MAX_BUNDLE_BYTES:
        shutil.move(str(bundle), str(out / bundle.name))
    else:
        text += (f"\nThe result bundle ({bytes_ // (1024 * 1024)} MB) is over "
                 f"{MAX_BUNDLE_BYTES // (1024 * 1024)} MB, so only tests.json is uploaded.\n")
    (out / "failures.md").write_text(text)
    report_to(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
