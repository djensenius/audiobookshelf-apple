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
commands. BUNDLE moves into OUT only if it's at most MAX_BUNDLE_BYTES, and a JSON file over
MAX_JSON_BYTES is replaced by a valid, truncated one (`"truncated": true`, with the failed tests
or build errors that fit), so the uploaded artifact stays bounded. It exits 0 even if it can't
read BUNDLE (it warns instead), because the step that ran the tests has already failed. A job
that times out runs no report.
"""

import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys


MIB = 1024 * 1024
# The artifact holds at most the bundle, tests.json, build-results.json and failures.md.
MAX_BUNDLE_BYTES = 100 * MIB
MAX_JSON_BYTES = 10 * MIB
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


def write_json(path, raw, key, entries, notes):
    """Writes `raw` to `path`, or, if it's over MAX_JSON_BYTES, a valid JSON object marked
    "truncated" with as many of `entries` (None if `raw` couldn't be read) as fit, and a note."""
    original = len(raw.encode())
    if original <= MAX_JSON_BYTES:
        path.write_text(raw)
        return
    kept, used = [], 1024
    for entry in entries or []:
        entry_bytes = len(json.dumps(entry).encode()) + 2
        if used + entry_bytes > MAX_JSON_BYTES:
            break
        kept.append(entry)
        used += entry_bytes
    data = {"truncated": True, "originalBytes": original}
    if entries is None:
        data["unreadable"] = True
        kept_text = "none of its content, as it couldn't be read"
    else:
        data[key] = kept
        data["omitted"] = len(entries) - len(kept)
        kept_text = f"{len(kept)} of its {len(entries)} {key}"
    path.write_text(json.dumps(data))
    notes.append(f"\n{path.name} ({original // MIB} MB) is over {MAX_JSON_BYTES // MIB} MB, so the "
                 f"artifact's copy is truncated: it keeps {kept_text}.\n")


def report_tests(bundle, out, notes):
    """(whether `bundle`'s tests could be read, the report of its failed tests or None)."""
    result = xcresulttool("test-results", "tests", "--path", str(bundle), "--compact")
    if result.returncode != 0:
        warn(f"xcresulttool couldn't read {bundle}'s tests: {result.stderr.strip()}")
        return False, None
    found = None
    try:
        found = failures(json.loads(result.stdout))
    except (ValueError, AttributeError, TypeError) as error:
        warn(f"Couldn't read {bundle}'s tests: {error}")
    entries = None if found is None else [
        {"test": identifier, "issues": [truncated(issue) for issue in issues[:MAX_ISSUES]],
         "omittedIssues": max(0, len(issues) - MAX_ISSUES)}
        for identifier, issues in found]
    write_json(out / "tests.json", result.stdout, "failedTests", entries, notes)
    if found is None:
        return False, None
    return True, markdown(found) if found else None


def report_build(bundle, out, notes):
    """The report for `bundle`'s build errors, or None if it records none or can't be read."""
    result = xcresulttool("build-results", "--path", str(bundle), "--compact")
    if result.returncode != 0:
        warn(f"xcresulttool couldn't read {bundle}'s build results: {result.stderr.strip()}")
        return None
    errors = None
    try:
        errors = json.loads(result.stdout).get("errors") or []
        entries = [{**error, "message": truncated(str(error.get("message", "")))} for error in errors]
    except (ValueError, AttributeError, TypeError) as error:
        warn(f"Couldn't read {bundle}'s build results: {error}")
        entries = None
    write_json(out / "build-results.json", result.stdout, "errors", entries, notes)
    return build_errors(errors) if errors and entries is not None else None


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
    notes = []
    read, text = report_tests(bundle, out, notes)
    text = text or report_build(bundle, out, notes)
    if text is None:
        text = markdown([]) if read else (f"{TITLE}\n\nCouldn't read the tests in {code(str(bundle))}; "
                                          "see the step's log.\n")
    bytes_ = size(bundle)
    if bytes_ <= MAX_BUNDLE_BYTES:
        shutil.move(str(bundle), str(out / bundle.name))
    else:
        notes.append(f"\nThe result bundle ({bytes_ // MIB} MB) is over {MAX_BUNDLE_BYTES // MIB} MB, so "
                     "only its JSON is uploaded.\n")
    text += "".join(notes)
    (out / "failures.md").write_text(text)
    report_to(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
