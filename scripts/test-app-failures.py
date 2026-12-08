#!/usr/bin/env python3
"""Reports why `mise run test:app` failed in CI (ci.yml), from its result bundle (#856).

  test-app-failures.py BUNDLE OUT

Reads BUNDLE with `xcrun xcresulttool get test-results tests --schema-version 0.5.0` (Xcode
27.2) into OUT/tests.json, and writes each failed test's recorded issues (its "Failure Message"
nodes, including those of Swift Testing arguments and repetitions) to OUT/failures.md, the log
and $GITHUB_STEP_SUMMARY. If no test failed, the build's errors (`xcresulttool get
build-results`, into OUT/build-results.json) are reported instead. The report is capped at
MAX_ISSUES issues per test and MAX_REPORT characters, well under the summary's 1 MiB; the JSON
has the rest. The log copy is wrapped in ::stop-commands:: so failure text can't run workflow
commands. BUNDLE moves into OUT only if it's at most MAX_BUNDLE_BYTES, so the uploaded artifact
stays bounded. It exits 0 even if it can't read BUNDLE (it warns instead), because the step
that ran the tests has already failed. A job that times out runs no report.
"""

import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys


MAX_BUNDLE_BYTES = 100 * 1024 * 1024
MAX_ISSUES = 5
MAX_MESSAGE = 4000
MAX_REPORT = 64 * 1024
# Containers whose names make up a test's identifier; the test plan's is the scheme's.
CONTAINERS = ("Unit test bundle", "UI test bundle", "Test Suite")
TITLE = "## App test failures"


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


def longest_backticks(text):
    return max((len(run) for run in re.findall(r"`+", text)), default=0)


def fenced(text):
    """`text` in a Markdown code block whose fence no run of backticks in it closes."""
    fence = "`" * max(3, longest_backticks(text) + 1)
    return f"{fence}text\n{text}\n{fence}\n"


def code(text):
    """`text` as inline Markdown code, whatever backticks it has."""
    ticks = "`" * (longest_backticks(text) + 1)
    pad = " " if text.startswith("`") or text.endswith("`") else ""
    return f"{ticks}{pad}{text}{pad}{ticks}"


def truncated(text):
    if len(text) <= MAX_MESSAGE:
        return text
    return text[:MAX_MESSAGE] + f"\n… ({len(text) - MAX_MESSAGE} more characters)"


def capped(title, sections, more):
    """`title` and as many `sections` as fit in MAX_REPORT, then `more(count)` for the rest."""
    text = title
    for index, section in enumerate(sections):
        if len(text) + len(section) > MAX_REPORT - 200:
            return text + more(len(sections) - index)
        text += section
    return text


def markdown(found):
    if not found:
        return (f"{TITLE}\n\nThe result bundle records no failed test or issue, so the run failed for "
                "another reason; see the step's log.\n")
    sections = []
    for identifier, issues in found:
        section = f"\n### {code(identifier)}\n\n" + "".join(fenced(truncated(issue)) for issue in issues[:MAX_ISSUES])
        if len(issues) > MAX_ISSUES:
            section += f"\n… and {len(issues) - MAX_ISSUES} more issues; see tests.json in the artifact.\n"
        sections.append(section)
    return capped(f"{TITLE} ({len(found)})\n", sections,
                  lambda count: f"\n… and {count} more failed tests; see tests.json in the artifact.\n")


def build_errors(errors):
    """The build's errors from `xcresulttool get build-results`, for a run with no failed test."""
    sections = [f"\n### {code(error.get('targetName') or error.get('issueType', 'Error'))}\n\n"
                + fenced(truncated(error.get("message", "") + (f"\n{error['sourceURL']}" if error.get("sourceURL") else "")))
                for error in errors]
    return capped(f"{TITLE}\n\nNo test failed; the build reported {len(errors)} errors.\n", sections,
                  lambda count: f"\n… and {count} more errors; see build-results.json in the artifact.\n")


def escaped(text):
    """`text` as a workflow command's message: one line, which no `%` or newline can end early."""
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def warn(text):
    print(f"::warning::{escaped(text)}")


def xcresulttool(*args):
    return subprocess.run(["xcrun", "xcresulttool", "get", *args, "--schema-version", "0.5.0"],
                          capture_output=True, text=True)


def size(path):
    total = 0
    for directory, _, files in os.walk(path):
        total += sum(os.lstat(os.path.join(directory, name)).st_size for name in files)
    return total


def report_to(text):
    # Workflow commands in `text` (a failure message's line starting `::error::`, say) stay text.
    token = secrets.token_hex(16)
    print(f"::stop-commands::{token}")
    print(text, end="" if text.endswith("\n") else "\n")
    print(f"::{token}::")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as out:
            out.write(text)


def report_tests(bundle, out):
    """(whether `bundle`'s tests could be read, the report of its failed tests or None)."""
    result = xcresulttool("test-results", "tests", "--path", str(bundle), "--compact")
    if result.returncode != 0:
        warn(f"xcresulttool couldn't read {bundle}'s tests: {result.stderr.strip()}")
        return False, None
    (out / "tests.json").write_text(result.stdout)
    try:
        found = failures(json.loads(result.stdout))
    except (ValueError, AttributeError, TypeError) as error:
        warn(f"Couldn't read {bundle}'s tests: {error}")
        return False, None
    return True, markdown(found) if found else None


def report_build(bundle, out):
    """The report for `bundle`'s build errors, or None if it records none or can't be read."""
    result = xcresulttool("build-results", "--path", str(bundle), "--compact")
    if result.returncode != 0:
        warn(f"xcresulttool couldn't read {bundle}'s build results: {result.stderr.strip()}")
        return None
    (out / "build-results.json").write_text(result.stdout)
    try:
        errors = json.loads(result.stdout).get("errors") or []
        return build_errors(errors) if errors else None
    except (ValueError, AttributeError, TypeError) as error:
        warn(f"Couldn't read {bundle}'s build results: {error}")
        return None


def main(args):
    if len(args) != 2:
        print("Usage: test-app-failures.py BUNDLE OUT", file=sys.stderr)
        return 2
    bundle, out = Path(args[0]), Path(args[1])
    out.mkdir(parents=True, exist_ok=True)
    if not bundle.is_dir():
        report_to(f"{TITLE}\n\nNo result bundle at {code(str(bundle))}: test:app stopped before xcodebuild "
                  "ran; see its log.\n")
        return 0
    read, text = report_tests(bundle, out)
    text = text or report_build(bundle, out)
    if text is None:
        text = markdown([]) if read else (f"{TITLE}\n\nCouldn't read the tests in {code(str(bundle))}; "
                                          "see the step's log.\n")
    bytes_ = size(bundle)
    if bytes_ <= MAX_BUNDLE_BYTES:
        shutil.move(str(bundle), str(out / bundle.name))
    else:
        text += (f"\nThe result bundle ({bytes_ // (1024 * 1024)} MB) is over "
                 f"{MAX_BUNDLE_BYTES // (1024 * 1024)} MB, so only its JSON is uploaded.\n")
    (out / "failures.md").write_text(text)
    report_to(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
