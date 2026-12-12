#!/usr/bin/env python3
"""Regressions for CI's UI-test run: python3 scripts/ui-test-ci-tests.py (mise run test:ui:runner).

Runs scripts/ui-test-ci.sh with fake `mise` and `xcrun` commands, scripts/ui-test-results.py on
result trees shaped like xcresulttool 0.5.0's (Xcode 27.2), test:ui's script from mise.toml,
workflow gate/build scripts with fake commands, and ci.yml's test:app failure report
(scripts/test-app-failures.py, #856), in owned temporary directories. No Xcode,
simulator or build is needed; included in mise lint:repo on Linux and macOS.
"""

import contextlib
import importlib.util
import io
import itertools
import json
import os
from pathlib import Path
import re
import runpy
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parent.parent
RESULTS = runpy.run_path(str(ROOT / "scripts/ui-test-results.py"))
IPAD_EVIDENCE = runpy.run_path(str(ROOT / "scripts/ui-test-ipad-evidence.py"))
BUNDLE = "AudiobookshelfUITests"
LIMITS = ["-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "600",
          "-maximum-test-execution-time-allowance", "600"]
OUT = ".build/ui-tests"

# `mise run test:ui -- <args>`: records the call, then follows the case's script.json, one step
# per call: its exit status, the result bundle's tests.json and the enumerated tests.
FAKE_MISE = r'''
import json, os, sys
from pathlib import Path
root = Path(os.environ["CASE_ROOT"])
assert sys.argv[1:4] == ["run", "test:ui", "--"], sys.argv
args = sys.argv[4:]
with (root / "calls.jsonl").open("a") as out:
    out.write(json.dumps({"action": os.environ.get("ABS_UI_ACTION", "test"), "args": args}) + "\n")
calls = len((root / "calls.jsonl").read_text().splitlines())
steps = json.loads((root / "steps.json").read_text())
assert calls <= len(steps), f"unexpected call {calls}: {args}"
step = steps[calls - 1]
if "-resultBundlePath" in args:
    bundle = Path(args[args.index("-resultBundlePath") + 1])
    assert not bundle.exists(), "stale result bundle"
    if "tests" in step:
        bundle.mkdir(parents=True)
        (bundle / "tests.json").write_text(step["tests"])
if "-test-enumeration-output-path" in args and "selected" in step:
    Path(args[args.index("-test-enumeration-output-path") + 1]).write_text(step["selected"])
sys.exit(step["exit"])
'''

# `xcrun xcresulttool get test-results tests ... --path <bundle> --compact`: prints tests.json.
FAKE_XCRUN = r'''
import os, sys
from pathlib import Path
args = sys.argv[1:]
assert args[:4] == ["xcresulttool", "get", "test-results", "tests"], args
assert args[4:6] == ["--schema-version", "0.5.0"] and args[-1] == "--compact", args
with (Path(os.environ["CASE_ROOT"]) / "xcrun.log").open("a") as out:
    out.write(args[7] + "\n")
try:
    sys.stdout.write((Path(args[7]) / "tests.json").read_text())
except FileNotFoundError:
    sys.exit("error: no result bundle")
'''

# `xcodebuild <args>` for test:ui: records its arguments.
FAKE_XCODEBUILD = r'''
import json, os, sys
from pathlib import Path
with (Path(os.environ["CASE_ROOT"]) / "xcodebuild.jsonl").open("a") as out:
    out.write(json.dumps(sys.argv[1:]) + "\n")
'''


def case(name, result="Passed", children=None, details=None):
    node = {"nodeType": "Test Case", "name": name, "nodeIdentifier": f"X/{name}", "result": result}
    if children is not None:
        node["children"] = children
    if details is not None:
        node["details"] = details
    return node


def repetition(name, result, message=None):
    node = {"nodeType": "Repetition", "name": name, "result": result}
    if message is not None:
        node["children"] = [{"nodeType": "Failure Message", "name": message}]
    return node


def failed_twice(name):
    return case(name, "Failed", [repetition("First Run", "Failed", "failed"),
                                 repetition("Retry 1", "Failed", "failed")], "Failed after 2 retries")


def passed_on_retry(name):
    return case(name, "Passed", [repetition("First Run", "Failed", "Timed out while evaluating UI query"),
                                 repetition("Retry 1", "Passed")], "⚠️ Passed after 1 retry")


def timed_out(name):
    # Stopped by the time allowance: no repetition, as the runner ended.
    return case(name, "Failed", [{"nodeType": "Failure Message",
                                  "name": "Test exceeded execution time allowance of 10 minutes"}])


def diagnostic_case(children=None, result="Expected Failure"):
    if children is None:
        children = [
            {"nodeType": "Expected Failure", "name": "The connect screen has no selected tab: connect.address"},
            {"nodeType": "Expected Failure", "name": "The connect screen has no selected tab: tab.library"},
        ]
    return case("testMissingSelectedTabReportsHierarchy()", result, children)


def suite(name, *cases, result=None):
    failed = any(child.get("result") == "Failed" for child in cases)
    return {"nodeType": "Test Suite", "name": name, "result": result or ("Failed" if failed else "Passed"),
            "children": list(cases)}


def report(*suites, devices=1, bundle=BUNDLE):
    failed = any(child.get("result") == "Failed" for child in suites)
    result = "Failed" if failed else "Passed"
    return {
        "devices": [{"deviceId": f"DEVICE-{index}", "deviceName": "iPhone Duo"} for index in range(devices)],
        "testPlanConfigurations": [{"configurationId": "1", "configurationName": "Test Scheme Action"}],
        "testNodes": [{"nodeType": "Test Plan", "name": "Audiobookshelf", "result": result, "children": [
            {"nodeType": "UI test bundle", "name": bundle, "result": result, "children": list(suites)},
        ]}],
    }


def selection(*identifiers):
    return {"errors": [], "values": [{"testPlan": "Audiobookshelf", "disabledTests": [],
                                      "enabledTests": [{"identifier": item} for item in identifiers]}]}


def selected(tree):
    """Every test case in `tree`, as -enumerate-tests lists them."""
    return selection(*[f"{BUNDLE}/{child['name']}/{test['name']}"
                       for plan in tree["testNodes"] for bundle in plan["children"]
                       for child in bundle["children"] for test in child["children"]])


def first_run(*failed):
    """A full run: the flaky audit passes on its in-runner retry, and `failed` fail."""
    return report(
        suite("AccessibilityAuditTests", passed_on_retry("testScreensAtAccessibilitySize()"),
              case("testScreens()")),
        suite("TabBarTests", case("testTabBarHasEveryTabAndNoMore()"),
              case("testSeriesSectionOpensBarsoom()", "Skipped")),
        suite("FailingTests", *failed),
    )


class WorkflowTests(unittest.TestCase):
    """Check the actual workflow's gate, required legs and aggregate without GitHub or Xcode."""

    workflow = (ROOT / ".github/workflows/ui-tests.yml").read_text()

    def job(self, name):
        match = re.search(rf"(?ms)^  {re.escape(name)}:\n(.*?)(?=^  [a-z][a-z-]*:\n|\Z)", self.workflow)
        self.assertIsNotNone(match, name)
        return match.group(1)

    def step(self, job, name):
        match = re.search(rf"(?ms)^      - name: {re.escape(name)}\n(.*?)(?=^      - name: |\Z)", job)
        self.assertIsNotNone(match, name)
        return match.group(1)

    def script(self, step):
        match = re.search(r"(?m)^        run: \|\n((?:          .*\n|\n)*)", step)
        self.assertIsNotNone(match)
        return textwrap.dedent(match.group(1))

    def step_timeout(self, step):
        """The step's own timeout-minutes (not a nested key's), however its YAML is spaced."""
        lines = [line for line in step.splitlines() if line.strip() and not line.lstrip().startswith("#")]
        indent = len(lines[0]) - len(lines[0].lstrip())
        values = [re.fullmatch(r"timeout-minutes:\s*(\d+)\s*(?:#.*)?", line[indent:].rstrip())
                  for line in lines if len(line) - len(line.lstrip()) == indent]
        values = [int(match.group(1)) for match in values if match]
        self.assertEqual(len(values), 1, step)
        return values[0]

    def test_ipad_cold_build_step_is_bounded_to_40_minutes(self):
        # 40 minutes matches ci.yml's cold build-for-testing bound and fits the iPad job's 85 (#710).
        self.assertEqual(self.step_timeout(self.step(self.job("ipad"), "Build iPad UI tests")), 40)

    def test_gate_preserves_opt_in_and_nightly_decisions(self):
        self.assertIn("types: [opened, synchronize, reopened, labeled]", self.workflow)
        self.assertIn('cron: "0 7 * * *"', self.workflow)
        self.assertIn("workflow_dispatch:", self.workflow)
        self.assertIn("github.event.label.name != 'ready-to-ship'", self.workflow)
        gate = self.job("gate")
        decide = self.step(gate, "Decide")
        for binding in ("EVENT: ${{ github.event_name }}",
                        "HAS_LABEL: ${{ contains(github.event.pull_request.labels.*.name, 'ready-to-ship') }}",
                        "ACTION: ${{ github.event.action }}", "ADDED_LABEL: ${{ github.event.label.name }}"):
            self.assertIn(binding, decide)
        script = self.script(decide)
        with tempfile.TemporaryDirectory(prefix="ui-gate.") as directory:
            root = Path(directory)
            for name, body in (("date", "echo 1000000"), ("git", 'echo "$COMMIT_TIME"')):
                tool = root / name
                tool.write_text("#!/bin/sh\n" + body + "\n")
                tool.chmod(0o700)
            for event, label, action, added, commit, expected in (
                ("workflow_dispatch", "false", "", "", "0", "true"),
                ("pull_request", "false", "opened", "", "0", "false"),
                ("pull_request", "true", "synchronize", "", "0", "true"),
                ("pull_request", "true", "labeled", "ready-to-ship", "0", "true"),
                ("pull_request", "true", "labeled", "other", "0", "false"),
                ("schedule", "false", "", "", "999999", "true"),
                ("schedule", "false", "", "", "0", "false"),
            ):
                with self.subTest(event=event, action=action, added=added, commit=commit):
                    output = root / "output"
                    output.unlink(missing_ok=True)
                    env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                               EVENT=event, HAS_LABEL=label, ACTION=action, ADDED_LABEL=added,
                               COMMIT_TIME=commit, GITHUB_OUTPUT=str(output))
                    result = subprocess.run(["/bin/bash", "-e", "-c", script], env=env,
                                            capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(output.read_text(), f"run={expected}\n")

    def test_device_jobs_and_failure_evidence_remain_required(self):
        for name in ("iphone", "ipad"):
            with self.subTest(job=name):
                job = self.job(name)
                self.assertIn("    needs: gate\n", job)
                self.assertIn("    if: needs.gate.outputs.run == 'true'\n", job)
                self.assertIn("    runs-on: xcode-27\n", job)
                self.assertIn("    timeout-minutes: {}\n".format(115 if name == "iphone" else 85), job)
                self.assertNotIn("continue-on-error:", job)
                self.assertIn("scripts/with-runner-diagnostics.sh scripts/ui-test-ci.sh", job)
                self.assertIn("if: always() && env.IOS_SIMULATOR_ID != ''", job)
                self.assertIn("path: .build/ui-tests/", job)
                self.assertIn("retention-days: 7", job)
        iphone = self.job("iphone")
        self.assertIn("name: ui-tests-iphone-duo-attempt-${{ github.run_attempt }}", iphone)
        self.assertIn("if: failure()", self.step(iphone, "Upload the iPhone UI test results"))
        self.assertIn("mise run test:ui", self.step(iphone, "UI tests on macOS"))
        self.assertIn("com.apple.CoreSimulator.SimDeviceType.iPhone-Duo", iphone)
        ipad = self.job("ipad")
        build = self.step(ipad, "Build iPad UI tests")
        self.assertIn("com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB", ipad)
        self.assertLess(ipad.index("Build iPad UI tests"), ipad.index("UI tests on the iPad simulator (regular width)"))
        # The build goes through test:ui (checked in TestUITaskTests), so no argument list is duplicated.
        self.assertIn("          ABS_UI_PLATFORM: ios\n", build)
        self.assertIn("          ABS_UI_ACTION: build-for-testing\n", build)
        self.assertIn("        run: scripts/with-runner-diagnostics.sh mise run test:ui\n", build)
        self.assertNotIn("xcodebuild", build)
        step = self.step(ipad, "UI tests on the iPad simulator (regular width)")
        self.assertIn("timeout-minutes: 35", step)
        self.assertIn("ABS_UI_ACTION: test-without-building", step)
        self.assertIn("-only-testing:AudiobookshelfUITests/FixtureNavigationDiagnosticsTests", step)
        self.assertIn("-only-testing:AudiobookshelfUITests/MiniPlayerTests/testLongPressAtAccessibilitySizeShowsNoMenu", step)
        self.assertIn("-only-testing:AudiobookshelfUITests/PlayerToolbarTests/testPortraitToolbarShowsChaptersBookmarksAndUpNext", step)
        self.assertIn("-only-testing:AudiobookshelfUITests/SearchNavigationTests", step)
        self.assertIn("-only-testing:AudiobookshelfUITests/SearchTabSelectionTests/testSearchResultBackAndReturnToRootOnTabSwitch", step)
        self.assertIn("-only-testing:AudiobookshelfUITests/SearchTabSelectionTests/testRegularToCompactRepair", step)
        upload = self.step(ipad, "Upload the iPad UI test results")
        self.assertIn("steps.ipad-ui-tests.outcome == 'failure' || steps.ipad-retry-evidence.outcome == 'failure'",
                      upload)
        self.assertIn("name: ui-tests-ipad-attempt-${{ github.run_attempt }}", upload)
        inspect = self.step(ipad, "Inspect iPad retry evidence")
        self.assertIn("!cancelled() && steps.ipad-ui-tests.outcome == 'success'", inspect)
        self.assertIn("python3 scripts/ui-test-ipad-evidence.py", inspect)
        retry = self.step(ipad, "Upload iPad retry evidence")
        self.assertIn("!cancelled() && steps.ipad-retry-evidence.outputs.upload == 'true'", retry)
        self.assertIn("path: ${{ steps.ipad-retry-evidence.outputs.path }}", retry)
        self.assertIn("name: ui-tests-ipad-retry-attempt-${{ github.run_attempt }}", retry)
        self.assertIn("retention-days: 7", retry)
        self.assertIn("if-no-files-found: error", retry)

    def test_aggregate_runs_fail_closed_and_only_accepts_both_successes(self):
        job = self.job("ui-tests")
        self.assertIn("    name: UI tests\n", job)
        self.assertIn("    needs: [gate, iphone, ipad]\n", job)
        self.assertIn("    if: ${{ always() && (needs.gate.result != 'success' || needs.gate.outputs.run != 'false') }}\n", job)
        self.assertNotIn("continue-on-error:", job)
        step = self.step(job, "Require both UI legs")
        for env, expression in (("GATE_RESULT", "needs.gate.result"), ("RUN_UI", "needs.gate.outputs.run"),
                                ("IPHONE_RESULT", "needs.iphone.result"), ("IPAD_RESULT", "needs.ipad.result")):
            self.assertIn(f"{env}: ${{{{ {expression} }}}}", step)
        script = self.script(step)
        results = ("success", "failure", "cancelled", "skipped", "pending", "")
        for gate, run, iphone, ipad in itertools.product(results, ("true", "false", ""), results, results):
            env = dict(os.environ, GATE_RESULT=gate, RUN_UI=run, IPHONE_RESULT=iphone, IPAD_RESULT=ipad)
            result = subprocess.run(["/bin/bash", "-e", "-c", script], env=env,
                                    capture_output=True, text=True, timeout=5)
            success = gate == "success" and run == "true" and iphone == ipad == "success"
            self.assertEqual(result.returncode == 0, success, (gate, run, iphone, ipad, result.stdout))


class ResultTests(unittest.TestCase):
    failed_tests = staticmethod(RESULTS["failed_tests"])
    verify_passed = staticmethod(RESULTS["verify_passed"])

    def assert_not_retried(self, tree, message, enumeration=None, limit=3):
        with self.assertRaisesRegex(ValueError, message):
            self.failed_tests(tree, enumeration or selected(tree), limit)

    def test_a_test_that_failed_twice_or_timed_out_runs_again_and_one_that_passed_on_retry_doesnt(self):
        tree = first_run(failed_twice("testOne()"), timed_out("testTwo()"))
        self.assertEqual(self.failed_tests(tree, selected(tree), 3), [
            f"{BUNDLE}/FailingTests/testOne", f"{BUNDLE}/FailingTests/testTwo",
        ])

    def test_up_to_the_limit_runs_again_and_more_dont(self):
        tree = first_run(*[failed_twice(f"test{index}()") for index in range(3)])
        self.assertEqual(len(self.failed_tests(tree, selected(tree), 3)), 3)
        tree = first_run(*[failed_twice(f"test{index}()") for index in range(4)])
        self.assert_not_retried(tree, "4 tests failed, more than the 3")

    def test_a_run_without_a_failed_test_doesnt_run_again(self):
        tree = first_run(case("testExpected()", "Expected Failure"), case("testSkipped()", "Skipped"))
        self.assert_not_retried(tree, "No test failed")
        empty = report()
        empty["testNodes"][0]["result"] = "unknown"
        self.assert_not_retried(empty, "Test enumeration listed no tests", selection())

    def test_a_failure_outside_a_test_doesnt_run_again(self):
        tree = first_run(failed_twice("testOne()"))
        tree["testNodes"][0]["children"][0]["children"][0]["children"].append(
            {"nodeType": "Failure Message", "name": "Crash outside a test"})
        self.assert_not_retried(tree, "Unexpected Failure Message")
        tree = first_run(case("testOne()"))
        tree["testNodes"][0]["children"][0]["children"][2]["result"] = "Failed"
        self.assert_not_retried(tree, "Test Suite 'FailingTests' failed, but none of its tests did")
        tree = report(suite("Passing", case("testOne()")))
        tree["testNodes"][0]["children"][0]["result"] = "Failed"
        self.assert_not_retried(tree, "UI test bundle 'AudiobookshelfUITests' failed")

    def test_tests_without_a_result_dont_run_again(self):
        tree = first_run(failed_twice("testOne()"))
        enumeration = selected(tree)
        enumeration["values"][0]["enabledTests"].append({"identifier": f"{BUNDLE}/LaterTests/testNeverRan()"})
        self.assert_not_retried(tree, "1 without a result", enumeration)
        enumeration = selected(first_run())
        self.assert_not_retried(tree, "1 not selected", enumeration)
        # A build failure: the result bundle has the device, but no tests.
        self.assert_not_retried(dict(tree, testNodes=[]), "5 without a result", selected(tree))

    def test_unknown_shapes_and_results_fail_closed(self):
        unknown = first_run(case("testOne()", "unknown"))
        missing = first_run(case("testOne()"))
        del missing["testNodes"][0]["children"][0]["children"][2]["children"][0]["result"]
        objc = first_run(case("testOne", "Failed"))
        nested = first_run(suite("Inner", failed_twice("testOne()")))
        duplicate = first_run(failed_twice("testOne()"), failed_twice("testOne()"))
        device = first_run(failed_twice("testOne()"))
        device["testNodes"][0]["children"][0]["children"][2]["children"] = [
            {"nodeType": "Device", "name": "iPhone Duo", "result": "Failed",
             "children": [failed_twice("testOne()")]}]
        for tree, message in [
            (unknown, "has result 'unknown'"), (missing, "has result None"),
            (objc, "Unexpected test case 'testOne'"), (nested, "Unexpected Test Suite 'Inner'"),
            (duplicate, "appears twice"), (device, "Unexpected Device"),
            (first_run(failed_twice("testOne()")) | {"devices": []}, "one device, got 0"),
            (report(suite("Tests", failed_twice("testOne()")), devices=2), "one device, got 2"),
            (report(suite("Tests", failed_twice("testOne()")), bundle="Bundle.xctest"), "UI test bundle name"),
        ]:
            with self.subTest(message):
                with self.assertRaisesRegex(ValueError, re.escape(message)):
                    self.failed_tests(tree, selection(), 3)

    def test_enumeration_errors_fail_closed(self):
        tree = first_run(failed_twice("testOne()"))
        for enumeration, message in [
            (dict(selected(tree), errors=["Couldn't load the test bundle"]), "reported errors"),
            (selection(), "no tests"),
            (selection(f"{BUNDLE}/A/testA()", f"{BUNDLE}/A/testA()"), "a test twice"),
        ]:
            with self.subTest(message):
                with self.assertRaisesRegex(ValueError, message):
                    self.failed_tests(tree, enumeration, 3)

    def test_the_run_again_passes_only_if_each_test_ran_and_passed(self):
        retried = [f"{BUNDLE}/FailingTests/testOne", f"{BUNDLE}/FailingTests/testTwo"]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.verify_passed(report(suite("FailingTests", case("testOne()"), case("testTwo()"))), retried)
        self.assertEqual(output.getvalue().splitlines(), [f"Passed when run again: {name}()" for name in retried])
        empty = report()
        empty["testNodes"][0]["result"] = "unknown"
        for tree, retried_now, message in [
            (report(suite("FailingTests", case("testOne()"), failed_twice("testTwo()"))), retried, "testTwo(): Failed"),
            (report(suite("FailingTests", case("testOne()"), case("testTwo()", "Skipped"))), retried, "Skipped"),
            (report(suite("FailingTests", case("testOne()"))), retried, "Expected results"),
            (report(suite("FailingTests", case("testOne()"), case("testTwo()"), case("testThree()"))), retried,
             "Expected results"),
            (empty, retried, "Expected results"),
            (empty, [], "Expected results"),
        ]:
            with self.subTest(message):
                with self.assertRaisesRegex(ValueError, re.escape(message)):
                    self.verify_passed(tree, retried_now)

    def test_diagnostic_retry_requires_both_named_synthetic_failures(self):
        test = f"{BUNDLE}/FixtureNavigationDiagnosticsTests/testMissingSelectedTabReportsHierarchy"
        valid = diagnostic_case()
        warning = {"nodeType": "Runtime Warning", "name": "A runtime warning"}
        for node in (valid, diagnostic_case(valid["children"], "Passed"),
                     diagnostic_case(valid["children"] + [warning])):
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.verify_passed(report(suite("FixtureNavigationDiagnosticsTests", node)), [test])
            self.assertIn(f"Passed when run again: {test}()", output.getvalue())

        invalid = [
            diagnostic_case([]),
            diagnostic_case([], "Passed"),
            case("testMissingSelectedTabReportsHierarchy()", "Passed"),
            diagnostic_case(valid["children"][:1]),
            diagnostic_case(valid["children"][:1], "Passed"),
            diagnostic_case([valid["children"][0], valid["children"][0]]),
            diagnostic_case(valid["children"] + [{"nodeType": "Failure Message", "name": "unexpected"}]),
            diagnostic_case(valid["children"] + [{"nodeType": "Failure Message", "name": "unexpected"}], "Passed"),
            diagnostic_case(valid["children"] + [{"nodeType": "Runtime Warning", "result": "Failed"}]),
            diagnostic_case(valid["children"], "Skipped"),
            diagnostic_case(valid["children"], "Failed"),
        ]
        for node in invalid:
            with self.subTest(node=node), self.assertRaisesRegex(ValueError, "Not passed when run again"):
                self.verify_passed(report(suite("FixtureNavigationDiagnosticsTests", node)), [test])
        other = f"{BUNDLE}/OtherTests/testMissingSelectedTabReportsHierarchy"
        with self.assertRaisesRegex(ValueError, "Not passed when run again"):
            self.verify_passed(report(suite("OtherTests", valid)), [other])


class IPadRetryEvidenceTests(unittest.TestCase):
    inspect = staticmethod(IPAD_EVIDENCE["inspect"])

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="ipad-retry-evidence.")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bundle = self.root / ".build/ui-tests/first.xcresult"
        self.bundle.mkdir(parents=True)
        binaries = self.root / "bin"
        binaries.mkdir()
        xcrun = binaries / "xcrun"
        xcrun.write_text(f"#!{sys.executable}\n" + FAKE_XCRUN)
        xcrun.chmod(0o700)
        self.output = self.root / "output"
        self.output.touch()
        self.env = dict(os.environ, CASE_ROOT=str(self.root), GITHUB_OUTPUT=str(self.output),
                        PATH=str(binaries) + os.pathsep + os.environ["PATH"])

    def tree(self, *tests):
        return report(suite("FixtureNavigationDiagnosticsTests", diagnostic_case()),
                      suite("MiniPlayerTests", *tests))

    def run_evidence(self, first, retried=None, expected=0):
        (self.bundle / "tests.json").write_text(json.dumps(first))
        if retried is not None:
            bundle = self.bundle.parent / "retried.xcresult"
            bundle.mkdir()
            (bundle / "tests.json").write_text(json.dumps(retried))
        result = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/ui-test-ipad-evidence.py")],
                                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_only_real_repetitions_trigger_retry_artifacts(self):
        clean = self.tree(case("testMini()"))
        self.assertEqual(self.inspect(clean), ([], []))
        result = self.run_evidence(clean)
        self.assertIn("No iPad UI test retry", result.stdout)
        self.assertEqual(self.output.read_text(), "")

        repeated = self.tree(passed_on_retry("testMini()"))
        name = f"{BUNDLE}/MiniPlayerTests/testMini()"
        self.assertEqual(self.inspect(repeated), ([name], []))
        result = self.run_evidence(repeated)
        self.assertIn("iPad UI retry evidence: .build/ui-tests/first.xcresult", result.stdout)
        self.assertEqual(self.output.read_text(), "upload=true\npath=.build/ui-tests/first.xcresult\n")

    def test_separate_retry_keeps_first_bundle(self):
        first = self.tree(failed_twice("testMini()"))
        again = report(suite("MiniPlayerTests", case("testMini()")))
        result = self.run_evidence(first, again)
        self.assertIn("Passed when run again:", result.stdout)
        self.assertEqual(self.output.read_text(), "upload=true\npath=.build/ui-tests/first.xcresult\n")

    def test_separate_diagnostic_retry_requires_real_expected_failures(self):
        name = "testMissingSelectedTabReportsHierarchy()"
        first = report(suite("FixtureNavigationDiagnosticsTests", failed_twice(name)))
        again = report(suite("FixtureNavigationDiagnosticsTests", diagnostic_case()))
        repeated, failed = self.inspect(first, again)
        self.assertEqual(repeated, failed)
        invalid = report(suite("FixtureNavigationDiagnosticsTests", case(name, "Passed")))
        with self.assertRaisesRegex(ValueError, "Not passed when run again"):
            self.inspect(first, invalid)

    def test_incomplete_or_failed_evidence_fails_closed(self):
        diagnostic = f"{BUNDLE}/FixtureNavigationDiagnosticsTests/testMissingSelectedTabReportsHierarchy()"
        invalid = report(suite("FixtureNavigationDiagnosticsTests",
                               case("testMissingSelectedTabReportsHierarchy()", "Passed")))
        failed = report(suite("FixtureNavigationDiagnosticsTests",
                              diagnostic_case([repetition("First Run", "Failed"),
                                               repetition("Retry 1", "Expected Failure")], "Failed")))
        malformed = self.tree(case("testMini()", "Passed", [repetition("Retry 1", "Passed")]))
        missing_repetitions = self.tree(case("testMini()", "Passed", details="Passed after 1 retry"))
        contradictory = self.tree(case("testMini()", "Passed",
                                       [repetition("First Run", "Failed"), repetition("Retry 1", "Failed")]))
        hidden_failure = self.tree(case("testMini()", "Passed", [{"nodeType": "Failure Message", "name": "failed"}]))
        unknown = self.tree(case("testMini()", "Passed", [{"nodeType": "Unknown", "name": "unknown"}]))
        for tree in (invalid, failed, malformed, missing_repetitions, contradictory, hidden_failure, unknown,
                     report(suite("MiniPlayerTests", case("testMini()")))):
            with self.subTest(tree=tree), self.assertRaises(ValueError):
                self.inspect(tree)
        self.assertIn(diagnostic, RESULTS["test_cases"](failed))
        result = self.run_evidence(failed, expected=1)
        self.assertIn("xcodebuild succeeded but its result bundle reports failed tests", result.stderr)
        self.assertEqual(self.output.read_text(), "")

    def test_unreadable_bundle_fails_closed(self):
        result = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/ui-test-ipad-evidence.py")],
                                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("iPad retry evidence unavailable", result.stderr)
        self.assertEqual(self.output.read_text(), "")

    def test_oversized_bundle_uploads_bounded_failure_messages(self):
        with (self.bundle / "large").open("wb") as file:
            file.truncate(100 * 1024 * 1024 + 1)
        result = self.run_evidence(self.tree(passed_on_retry("testMini()")))
        self.assertIn("without attachments", result.stdout)
        self.assertEqual(self.output.read_text(), "upload=true\npath=.build/ui-retry-evidence/summary.json\n")
        summary = json.loads((self.root / ".build/ui-retry-evidence/summary.json").read_text())
        self.assertEqual(summary["tests"][0]["issues"], ["Timed out while evaluating UI query"])

    def test_symlinked_bundle_content_fails_closed(self):
        (self.bundle / "link").symlink_to(self.root)
        result = self.run_evidence(self.tree(passed_on_retry("testMini()")), expected=1)
        self.assertIn("symbolic link", result.stderr)
        self.assertEqual(self.output.read_text(), "")


class ScriptTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="ui-test-ci.")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "scripts").mkdir()
        for name in ("ui-test-ci.sh", "ui-test-results.py"):
            shutil.copyfile(ROOT / "scripts" / name, self.root / "scripts" / name)
        binaries = self.root / "bin"
        binaries.mkdir()
        for name, source in (("mise", FAKE_MISE), ("xcrun", FAKE_XCRUN), ("xcodebuild", FAKE_XCODEBUILD)):
            (binaries / name).write_text(f"#!{sys.executable}\n" + source)
            (binaries / name).chmod(0o700)
        self.env = dict(os.environ, CASE_ROOT=str(self.root), PATH=str(binaries) + os.pathsep + os.environ["PATH"])
        for key in ("GITHUB_ACTIONS", "ABS_UI_ACTION", "ABS_UI_PLATFORM", "IOS_SIMULATOR_ID"):
            self.env.pop(key, None)

    def run_script(self, steps, expected, args=()):
        (self.root / "steps.json").write_text(json.dumps([
            {key: value if key == "exit" or isinstance(value, str) else json.dumps(value)
             for key, value in step.items()}
            for step in steps
        ]))
        result = subprocess.run(["/bin/bash", str(self.root / "scripts/ui-test-ci.sh"), *args],
                                env=self.env, cwd=self.root, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        self.assertEqual(len(self.calls()), len(steps), result.stdout + result.stderr)
        return result

    def calls(self):
        path = self.root / "calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def assert_first_run(self, call, extra=()):
        self.assertEqual(call, {"action": "test", "args": [
            "-resultBundlePath", f"{OUT}/first.xcresult", "-retry-tests-on-failure", "-test-iterations", "2",
            *LIMITS, *extra,
        ]})

    def assert_selection(self, call, extra=()):
        self.assertEqual(call, {"action": "test-without-building", "args": [
            "-enumerate-tests", "-test-enumeration-format", "json", "-test-enumeration-style", "flat",
            "-test-enumeration-output-path", f"{OUT}/selected.json", *extra,
        ]})

    def test_a_passing_run_is_the_only_run(self):
        self.run_script([{"exit": 0}], 0)
        self.assert_first_run(self.calls()[0])
        self.assertFalse((self.root / "xcrun.log").exists())

    def test_only_the_failed_tests_run_again_without_building_and_decide(self):
        tree = first_run(failed_twice("testOne()"), timed_out("testTwo()"), case("testThree()"))
        again = report(suite("FailingTests", case("testOne()"), case("testTwo()")))
        self.env["GITHUB_ACTIONS"] = "true"
        result = self.run_script([
            {"exit": 65, "tests": tree}, {"exit": 0, "selected": selected(tree)}, {"exit": 0, "tests": again},
        ], 0)
        first, selection_call, retry = self.calls()
        self.assert_first_run(first)
        self.assert_selection(selection_call)
        self.assertEqual(retry, {"action": "test-without-building", "args": [
            "-resultBundlePath", f"{OUT}/retried.xcresult", *LIMITS,
            f"-only-testing:{BUNDLE}/FailingTests/testOne", f"-only-testing:{BUNDLE}/FailingTests/testTwo",
        ]})
        self.assertIn(f"Passed when run again: {BUNDLE}/FailingTests/testTwo()", result.stdout)
        self.assertIn(f"::warning title=UI tests passed when run again::Failed, then passed when run again: "
                      f"{BUNDLE}/FailingTests/testOne {BUNDLE}/FailingTests/testTwo\n", result.stdout)

    def test_a_test_that_fails_again_fails_the_step(self):
        tree = first_run(failed_twice("testOne()"))
        self.run_script([
            {"exit": 65, "tests": tree}, {"exit": 0, "selected": selected(tree)},
            {"exit": 65, "tests": report(suite("FailingTests", timed_out("testOne()")))},
        ], 65)

    def test_diagnostic_failure_then_verified_expected_failures_passes(self):
        name = "testMissingSelectedTabReportsHierarchy()"
        test = f"{BUNDLE}/FixtureNavigationDiagnosticsTests/{name[:-2]}"
        first = report(suite("FixtureNavigationDiagnosticsTests", failed_twice(name)))
        again = report(suite("FixtureNavigationDiagnosticsTests", diagnostic_case()))
        self.env["GITHUB_ACTIONS"] = "true"
        result = self.run_script([
            {"exit": 65, "tests": first}, {"exit": 0, "selected": selected(first)}, {"exit": 0, "tests": again},
        ], 0)
        self.assertIn(f"Passed when run again: {test}()", result.stdout)
        self.assertIn(f"Failed, then passed when run again: {test}", result.stdout)

    def test_a_run_again_that_exits_0_without_passing_each_test_fails_the_step(self):
        tree = first_run(failed_twice("testOne()"), failed_twice("testTwo()"))
        empty = report()
        empty["testNodes"][0]["result"] = "unknown"
        for again in (empty, report(suite("FailingTests", case("testOne()"))),
                      report(suite("FailingTests", case("testOne()"), case("testTwo()", "Skipped")))):
            with self.subTest(again=again):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.run_script([
                    {"exit": 65, "tests": tree}, {"exit": 0, "selected": selected(tree)},
                    {"exit": 0, "tests": again},
                ], 1)
                self.assertIn("error: UI test results:", result.stderr)

    def test_other_failures_keep_the_first_runs_status_without_running_again(self):
        tree = first_run(failed_twice("testOne()"))
        four = first_run(*[failed_twice(f"test{index}()") for index in range(4)])
        none = first_run(case("testOne()", "Expected Failure"))
        missing = selected(tree)
        missing["values"][0]["enabledTests"].append({"identifier": f"{BUNDLE}/LaterTests/testNeverRan()"})
        for name, steps in [
            ("no result bundle", [{"exit": 65}]),
            ("unreadable results", [{"exit": 65, "tests": "{not json"}, {"exit": 0, "selected": selected(tree)}]),
            ("more than three", [{"exit": 65, "tests": four}, {"exit": 0, "selected": selected(four)}]),
            ("no failed test", [{"exit": 65, "tests": none}, {"exit": 0, "selected": selected(none)}]),
            ("a test never ran", [{"exit": 65, "tests": tree}, {"exit": 0, "selected": missing}]),
            ("enumeration failed", [{"exit": 65, "tests": tree}, {"exit": 70}]),
            ("enumeration unreadable", [{"exit": 65, "tests": tree}, {"exit": 0, "selected": "[]"}]),
        ]:
            with self.subTest(name):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.run_script(steps, 65)
                self.assertIn("error: UI tests failed (exit 65), and aren't run again", result.stderr)

    def test_a_first_run_stopped_by_a_signal_doesnt_run_again(self):
        tree = first_run(failed_twice("testOne()"))
        for status in (137, 143):
            with self.subTest(status=status):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.run_script([{"exit": status, "tests": tree}], status)
                self.assertIn(f"error: UI tests failed (exit {status}), and aren't run again: the first run was "
                              "stopped by a signal", result.stderr)
                self.assertFalse((self.root / "xcrun.log").exists())

    def test_the_caller_cant_pick_the_result_bundle(self):
        for args in (["-resultBundlePath", "/tmp/ui.xcresult"], ["-jobs", "2", "-resultBundlePath=/tmp/ui.xcresult"]):
            with self.subTest(args=args):
                result = self.run_script([], 2, args)
                self.assertIn("error: don't pass -resultBundlePath", result.stderr)

    def test_arguments_go_to_the_first_run_and_its_selection_only(self):
        only = f"-only-testing:{BUNDLE}/FailingTests"
        tree = report(suite("FailingTests", failed_twice("testOne()"), case("testTwo()")))
        self.run_script([
            {"exit": 65, "tests": tree}, {"exit": 0, "selected": selected(tree)},
            {"exit": 0, "tests": report(suite("FailingTests", case("testOne()")))},
        ], 0, [only, "-jobs", "2"])
        first, selection_call, retry = self.calls()
        self.assert_first_run(first, [only, "-jobs", "2"])
        self.assert_selection(selection_call, [only, "-jobs", "2"])
        self.assertEqual(retry["args"][-1:], [f"-only-testing:{BUNDLE}/FailingTests/testOne"])
        self.assertNotIn(only, retry["args"])

    def test_old_results_are_removed_first(self):
        for name in ("first.xcresult", "retried.xcresult"):
            (self.root / OUT / name).mkdir(parents=True)
        tree = first_run(failed_twice("testOne()"))
        self.run_script([
            {"exit": 65, "tests": tree}, {"exit": 0, "selected": selected(tree)},
            {"exit": 0, "tests": report(suite("FailingTests", case("testOne()")))},
        ], 0)


def process_state(pid):
    """The state code of process `pid` (`Z` for an exited, unreaped one), or None if there is none."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return None
    if Path("/proc/self/stat").exists():
        try:
            # The command name in parentheses may contain spaces; the state follows it.
            return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
        except (FileNotFoundError, ProcessLookupError):
            # Reaped before or while the file was read.
            return None
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    if state:
        return state[:1]
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return None
    raise RuntimeError(f"ps reported no state for live process {pid}")


class RunnerDiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="runner-diagnostics.")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        binaries = self.root / "bin"
        binaries.mkdir()
        collector = """#!/usr/bin/env bash
printf '%s\\n' "${0##*/}" >> "$DIAGNOSTICS_LOG"
if [[ "${0##*/}" == "$FAIL_COLLECTOR" ]]; then exit 7; fi
"""
        for name in ("memory_pressure", "vm_stat", "df"):
            path = binaries / name
            path.write_text(collector)
            path.chmod(0o700)
        command = binaries / "test-command"
        command.write_text("""#!/usr/bin/env bash
for _ in {1..500}; do
  if [[ -f "$SLEEP_PID_FILE" ]]; then exit "$COMMAND_STATUS"; fi
  /bin/sleep 0.01
done
exit 66
""")
        command.chmod(0o700)
        descendant_command = binaries / "signal-descendant"
        descendant_command.write_text(f"#!{sys.executable}\n" + r'''
import os, select, signal, sys
from pathlib import Path
def received(signum, frame):
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    marker = Path(os.environ["DESCENDANT_SIGNAL_FILE"])
    temporary = marker.with_suffix(".tmp")
    temporary.write_text("received")
    temporary.replace(marker)
    sys.exit(0)
signal.signal(signal.SIGINT, received)
signal.signal(signal.SIGTERM, received)
Path(os.environ["DESCENDANT_READY_FILE"]).touch()
select.select([int(os.environ["COMMAND_CONTROL_FD"])], [], [], 60)
''')
        descendant_command.chmod(0o700)
        signal_command = binaries / "signal-command"
        signal_command.write_text(f"#!{sys.executable}\n" + r'''
import os, select, signal, subprocess, time
from pathlib import Path

stopped = False
def stop(signum, frame):
    global stopped
    stopped = True
    Path(os.environ["SIGNAL_FILE"]).write_text("terminated")
signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
control = int(os.environ["COMMAND_CONTROL_FD"])
pid = Path(os.environ["COMMAND_PID_FILE"])
pid.with_suffix(".pid.actual").write_text(str(os.getpid()))
temporary = pid.with_suffix(".pid.tmp")
temporary.write_text("invalid\n" if os.environ["BAD_COMMAND_PID"] == "1" else f"{os.getpid()}\n")
temporary.replace(pid)
# The descendant also holds the independent control and ownership pipes. It can
# stop on control EOF even if its command parent dies before reaping it.
done = int(os.environ["FIXTURE_DONE_FD"])
child = subprocess.Popen(
    ["signal-descendant"],
    pass_fds=(control, done),
)
while not Path(os.environ["DESCENDANT_READY_FILE"]).exists() and child.poll() is None:
    if select.select([control], [], [], 0.01)[0]:
        break
descendant = Path(os.environ["DESCENDANT_PID_FILE"])
temporary = descendant.with_suffix(".pid.tmp")
temporary.write_text("")
held = os.environ["HOLD_PID_PUBLICATION"] == "1"
if held:
    Path(os.environ["PUBLICATION_HELD_FILE"]).touch()
while held and not Path(os.environ["PUBLICATION_RELEASE_FILE"]).exists() and not stopped:
    if select.select([control], [], [], 0.01)[0]:
        stopped = True
if not held or (not stopped and Path(os.environ["PUBLICATION_RELEASE_FILE"]).exists()):
    temporary.write_text(f"{child.pid}\n")
    temporary.replace(descendant)
while child.poll() is None:
    if select.select([control], [], [], 0.01)[0]:
        break
try:
    child.wait(timeout=5)
except subprocess.TimeoutExpired:
    child.kill()
    child.wait(timeout=5)
release = os.environ.get("COMMAND_EXIT_RELEASE_FILE")
if release:
    deadline = time.monotonic() + 10
    while not Path(release).exists():
        if time.monotonic() >= deadline:
            raise TimeoutError("command exit was not released")
        time.sleep(0.01)
''')
        signal_command.chmod(0o700)
        sleeper = binaries / "sleep"
        sleeper.write_text(f"#!{sys.executable}\n" + r'''
import os, select, signal, sys
from pathlib import Path
pid = Path(os.environ["SLEEP_PID_FILE"])
starts = os.environ.get("SAMPLER_STARTS_FILE")
if starts:
    with open(starts, "a") as out:
        out.write("start\n")
    # A broken EOF fixture must not make the real monitor loop without bound.
    if len(Path(starts).read_text().splitlines()) >= 2:
        sys.exit(1)
temporary = pid.with_suffix(".pid.tmp")
temporary.write_text(f"{os.getpid()}\n")
temporary.replace(pid)
if "SAMPLER_CONTROL_FD" not in os.environ:
    os.execv("/bin/sleep", ["/bin/sleep", *sys.argv[1:]])
signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(0))
if select.select([int(os.environ["SAMPLER_CONTROL_FD"])], [], [], 60)[0]:
    # The real monitor stops on a failed sleep; success would start another.
    sys.exit(1)
''')
        sleeper.chmod(0o700)
        self.sleep_pid_file = self.root / "sleep.pid"
        self.command_pid_file = self.root / "command.pid"
        self.descendant_pid_file = self.root / "descendant.pid"
        self.env = dict(os.environ, PATH=str(binaries) + os.pathsep + os.environ["PATH"],
                        DIAGNOSTICS_LOG=str(self.root / "collectors.log"), FAIL_COLLECTOR="memory_pressure",
                        SLEEP_PID_FILE=str(self.sleep_pid_file), COMMAND_PID_FILE=str(self.command_pid_file),
                        DESCENDANT_PID_FILE=str(self.descendant_pid_file),
                        DESCENDANT_READY_FILE=str(self.root / "descendant-ready"),
                        DESCENDANT_SIGNAL_FILE=str(self.root / "descendant-signal"),
                        PUBLICATION_HELD_FILE=str(self.root / "publication-held"),
                        PUBLICATION_RELEASE_FILE=str(self.root / "publication-release"),
                        COMMAND_EXIT_RELEASE_FILE="",
                        SIGNAL_FILE=str(self.root / "signal"))

    def test_a_failed_collector_doesnt_replace_the_wrapped_command_status(self):
        script = ROOT / "scripts/with-runner-diagnostics.sh"
        for status in (0, 65):
            with self.subTest(status=status):
                (self.root / "collectors.log").unlink(missing_ok=True)
                self.sleep_pid_file.unlink(missing_ok=True)
                read_fd, write_fd = os.pipe()
                done_fd, done_writer = os.pipe()
                self.fixture_controls = [write_fd]
                try:
                    process = subprocess.Popen(
                        [str(script), "test-command"],
                        env=dict(self.env, COMMAND_STATUS=str(status), SAMPLER_CONTROL_FD=str(read_fd)),
                        pass_fds=(read_fd, done_writer), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                    )
                except BaseException:
                    self.stop_fixture_controls()
                    os.close(done_fd)
                    raise
                finally:
                    os.close(read_fd)
                    os.close(done_writer)
                try:
                    stdout, stderr = process.communicate(timeout=5)
                    self.assertEqual(process.returncode, status, stdout + stderr)
                    self.assertIn("memory_pressure exited with status 7", stdout)
                    collectors = (self.root / "collectors.log").read_text().splitlines()
                    self.assertIn("vm_stat", collectors)
                    self.assertIn("df", collectors)
                    sleeper_pid = int(self.sleep_pid_file.read_text())
                    with self.assertRaises(ProcessLookupError):
                        os.kill(sleeper_pid, 0)
                finally:
                    original = sys.exc_info()[1]
                    try:
                        self.cleanup_signal_fixture(process, self.root / "publication-release", done_fd)
                    except BaseException as cleanup_error:
                        if original is not None:
                            raise cleanup_error from original
                        raise

    def test_signals_are_forwarded_to_the_command_and_the_monitor_is_reaped(self):
        for interrupt, status in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
            with self.subTest(signal=interrupt):
                self.exercise_signal(interrupt, status)

    def test_incomplete_pid_is_not_published(self):
        self.exercise_signal(signal.SIGTERM, 143, hold_publication=True)

    def test_cleanup_when_publication_does_not_finish(self):
        with self.assertRaisesRegex(AssertionError, "controlled failure"):
            self.exercise_signal(signal.SIGTERM, 143, hold_publication=True, fail_while_held=True)
        command_pid = int(self.command_pid_file.read_text())
        with self.assertRaises(ProcessLookupError):
            os.killpg(command_pid, 0)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(self.sleep_pid_file.read_text()), 0)

    def test_cleanup_after_invalid_pid(self):
        with self.assertRaises(ValueError):
            self.exercise_signal(signal.SIGTERM, 143, bad_command_pid=True)
        command_pid = int(self.command_pid_file.with_suffix(".pid.actual").read_text())
        with self.assertRaises(ProcessLookupError):
            os.killpg(command_pid, 0)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(self.sleep_pid_file.read_text()), 0)

    def test_cleanup_when_wrapper_exits_or_hangs_with_open_pipes(self):
        wrapper = self.root / "exiting-wrapper"
        source = (ROOT / "scripts/with-runner-diagnostics.sh").read_text()
        source = source.replace(
            "monitor_pid=$!\n", 'monitor_pid=$!\nprintf "%s\\n" "$monitor_pid" > "$MONITOR_PID_FILE.tmp"\n'
            'mv "$MONITOR_PID_FILE.tmp" "$MONITOR_PID_FILE"\n', 1,
        )
        source = source.split('if wait "$command_pid"; then\n', 1)[0]
        wrapper.write_text(source + """
trap - EXIT
trap '' TERM
while [[ ! -f "$STUB_EXIT_FILE" ]]; do /bin/sleep 0.01; done
exit 0
""")
        wrapper.chmod(0o700)
        starts = self.root / "sampler-starts"
        monitor = self.root / "monitor.pid"
        self.env.update(SAMPLER_STARTS_FILE=str(starts), MONITOR_PID_FILE=str(monitor))
        for mode in ("exit", "hang"):
            with self.subTest(mode=mode):
                starts.unlink(missing_ok=True)
                monitor.unlink(missing_ok=True)
                with self.assertRaisesRegex(AssertionError, f"controlled failure after wrapper {mode}"):
                    self.exercise_signal(signal.SIGTERM, 143, wrapper=wrapper, wrapper_mode=mode)
                self.assertEqual(starts.read_text().splitlines(), ["start"], "monitor restarted the sampler")
                # An exiting wrapper orphans the command and monitor; reaping them is then up to
                # init or a subreaper, which a container may lack (#870). A zombie isn't running.
                for pid_file in (self.command_pid_file, self.descendant_pid_file, self.sleep_pid_file, monitor):
                    pid = int(pid_file.read_text())
                    deadline = time.monotonic() + 5
                    while (state := process_state(pid)) not in (None, "Z"):
                        if time.monotonic() >= deadline:
                            self.fail(f"fixture process {pid} ({pid_file.name}, state {state}) survived cleanup")
                        time.sleep(0.01)

    def test_an_exited_unreaped_process_is_not_running(self):
        child = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE)
        try:
            self.assertNotIn(process_state(child.pid), (None, "Z"))
            child.stdin.close()
            # Never poll the child here: that would reap it.
            deadline = time.monotonic() + 5
            while process_state(child.pid) != "Z":
                if time.monotonic() >= deadline:
                    self.fail("the exited child never became a zombie")
                time.sleep(0.01)
        finally:
            child.stdin.close()
            child.wait(timeout=5)
        self.assertIsNone(process_state(child.pid))

    def test_leader_only_signal_does_not_pass_descendant_assertion(self):
        # Hold the command until cleanup starts its second communicate. Killing the
        # wrapper before that call therefore necessarily orphans the command.
        command_release = self.root / "command-exit-release"
        self.env["COMMAND_EXIT_RELEASE_FILE"] = str(command_release)
        cleanup = self.cleanup_signal_fixture
        kills = []

        def observe_cleanup(process, release, done_fd):
            communicate = process.communicate
            kill = process.kill
            calls = 0

            def release_on_second_communicate(*args, **kwargs):
                nonlocal calls
                calls += 1
                if calls == 2:
                    command_release.touch()
                return communicate(*args, **kwargs)

            def record_kill():
                kills.append(command_release.exists())
                kill()

            with mock.patch.object(process, "communicate", side_effect=release_on_second_communicate), \
                 mock.patch.object(process, "kill", side_effect=record_kill):
                cleanup(process, release, done_fd)

        source = (ROOT / "scripts/with-runner-diagnostics.sh").read_text()
        original = 'kill -s "$signal" -- "-$command_pid"'
        self.assertIn(original, source)
        wrapper = self.root / "leader-only-wrapper"
        wrapper.write_text(source.replace(original, 'kill -s "$signal" -- "$command_pid"', 1))
        wrapper.chmod(0o700)
        with mock.patch.object(self, "cleanup_signal_fixture", side_effect=observe_cleanup):
            with self.assertRaisesRegex(AssertionError, "descendant did not receive"):
                self.exercise_signal(signal.SIGTERM, 143, wrapper=wrapper)
        self.assertTrue(command_release.exists())
        self.assertEqual(kills, [])
        self.assertEqual((self.root / "signal").read_text(), "terminated")
        self.assertFalse((self.root / "descendant-signal").exists())
        for pid_file in (self.command_pid_file, self.descendant_pid_file, self.sleep_pid_file):
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid_file.read_text()), 0)

    def test_cleanup_failure_reports_original_failure(self):
        cleanup = self.cleanup_signal_fixture

        def fail_after_cleanup(*args):
            cleanup(*args)
            raise RuntimeError("controlled cleanup failure")

        with mock.patch.object(self, "cleanup_signal_fixture", side_effect=fail_after_cleanup):
            with self.assertRaisesRegex(RuntimeError, "controlled cleanup failure") as error:
                self.exercise_signal(signal.SIGTERM, 143, hold_publication=True, fail_while_held=True)
        self.assertIsInstance(error.exception.__cause__, AssertionError)
        self.assertIn("controlled failure", str(error.exception.__cause__))

    def stop_fixture_controls(self):
        for fd in self.fixture_controls:
            os.close(fd)
        self.fixture_controls = []

    def cleanup_signal_fixture(self, process, release, done_fd):
        # Closing these test-owned pipes broadcasts EOF even if a fixture's parent has
        # died. The ownership pipe stays open until every fixture has exited; no PID
        # read from a file is ever used to signal a process.
        try:
            release.touch()
            if process.poll() is None:
                process.send_signal(signal.SIGTERM)
            try:
                process.communicate(timeout=2)
            except subprocess.TimeoutExpired:
                self.stop_fixture_controls()
                try:
                    # Let the command reap its child and the wrapper reap the command
                    # before falling back to killing a stuck wrapper.
                    process.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    if process.poll() is None:
                        process.kill()
                    process.communicate(timeout=5)
            self.stop_fixture_controls()
            if not select.select([done_fd], [], [], 5)[0] or os.read(done_fd, 1) != b"":
                raise TimeoutError("fixture processes did not close their ownership pipe")
        finally:
            try:
                self.stop_fixture_controls()
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
            finally:
                os.close(done_fd)
                for stream in (process.stdout, process.stderr):
                    if stream is not None:
                        stream.close()

    def exercise_signal(
        self, interrupt, status, *, hold_publication=False, fail_while_held=False, bad_command_pid=False,
        wrapper=None, wrapper_mode=None
    ):
        script = ROOT / "scripts/with-runner-diagnostics.sh"
        held = self.root / "publication-held"
        release = self.root / "publication-release"
        for path in (self.root / "signal", self.root / "descendant-ready", self.root / "descendant-signal",
                     self.command_pid_file, self.sleep_pid_file,
                     self.descendant_pid_file, held, release, self.root / "stub-exit"):
            path.unlink(missing_ok=True)
        reads, self.fixture_controls = zip(*(os.pipe() for _ in range(2)))
        self.fixture_controls = list(self.fixture_controls)
        done_fd, done_writer = os.pipe()
        env = dict(self.env, HOLD_PID_PUBLICATION="1" if hold_publication else "0",
                   BAD_COMMAND_PID="1" if bad_command_pid else "0",
                   COMMAND_CONTROL_FD=str(reads[0]), SAMPLER_CONTROL_FD=str(reads[1]),
                   FIXTURE_DONE_FD=str(done_writer),
                   STUB_EXIT_FILE=str(self.root / "stub-exit"))
        try:
            process = subprocess.Popen([str(wrapper or script), "signal-command"], env=env, stdout=subprocess.PIPE,
                                       stderr=subprocess.PIPE, text=True, pass_fds=(*reads, done_writer))
        except BaseException:
            self.stop_fixture_controls()
            os.close(done_fd)
            raise
        finally:
            for fd in reads:
                os.close(fd)
            os.close(done_writer)
        try:
            deadline = time.monotonic() + 5
            if hold_publication:
                while not (held.exists() and self.command_pid_file.exists() and self.sleep_pid_file.exists()):
                    if process.poll() is not None or time.monotonic() >= deadline:
                        self.fail("command or sampler did not start")
                    time.sleep(0.01)
                self.assertEqual(self.descendant_pid_file.with_suffix(".pid.tmp").read_text(), "")
                self.assertFalse(self.descendant_pid_file.exists())
                if fail_while_held:
                    self.fail("controlled failure")
                release.touch()
            while not (self.command_pid_file.exists() and self.sleep_pid_file.exists()
                       and self.descendant_pid_file.exists()):
                if process.poll() is not None or time.monotonic() >= deadline:
                    self.fail("command or sampler did not start")
                time.sleep(0.01)
            command_pid = int(self.command_pid_file.read_text())
            self.assertEqual(os.getpgid(command_pid), command_pid)
            descendant_pid = int(self.descendant_pid_file.read_text())
            self.assertEqual(os.getpgid(descendant_pid), command_pid)
            if wrapper_mode:
                if wrapper_mode == "exit":
                    (self.root / "stub-exit").touch()
                    process.wait(timeout=5)
                self.fail(f"controlled failure after wrapper {wrapper_mode}")
            process.send_signal(interrupt)
            deadline = time.monotonic() + 2
            while not (self.root / "descendant-signal").exists():
                if time.monotonic() >= deadline:
                    self.fail("descendant did not receive the forwarded signal")
                time.sleep(0.01)
            self.assertEqual((self.root / "descendant-signal").read_text(), "received")
            stdout, stderr = process.communicate(timeout=5)
            self.assertEqual(process.returncode, status, stdout + stderr)
            self.assertEqual((self.root / "signal").read_text(), "terminated")
            for pid_file in (self.command_pid_file, self.descendant_pid_file, self.sleep_pid_file):
                pid = int(pid_file.read_text())
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)
        finally:
            original = sys.exc_info()[1]
            try:
                self.cleanup_signal_fixture(process, release, done_fd)
            except BaseException as cleanup_error:
                if original is not None:
                    raise cleanup_error from original
                raise


class TestUITaskTests(unittest.TestCase):
    """test:ui's run script from mise.toml, with a fake xcodebuild."""

    SCRIPT = re.search(r'\[tasks\."test:ui"\]\n.*?\nrun = """\n(.*?)"""', (ROOT / "mise.toml").read_text(),
                       re.S).group(1)

    def setUp(self):
        self.assertNotIn("\\", self.SCRIPT)  # So the TOML string needs no unescaping.
        self.temporary = tempfile.TemporaryDirectory(prefix="test-ui.")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "test-ui.sh").write_text(self.SCRIPT)
        (self.root / "xcodebuild").write_text(f"#!{sys.executable}\n" + FAKE_XCODEBUILD)
        (self.root / "xcodebuild").chmod(0o700)
        self.env = dict(os.environ, CASE_ROOT=str(self.root), PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                        ABS_UI_PLATFORM="ios", IOS_SIMULATOR_ID="UDID")
        self.env.pop("ABS_UI_ACTION", None)

    def run_task(self, *args, expected=0):
        result = subprocess.run(["/bin/bash", str(self.root / "test-ui.sh"), *args], env=self.env,
                                cwd=self.root, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        path = self.root / "xcodebuild.jsonl"
        calls = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        path.unlink(missing_ok=True)
        return calls, result

    def test_runs_the_ui_test_bundle_unless_the_caller_picks_tests(self):
        common = ["-project", "Audiobookshelf.xcodeproj", "-scheme", "Audiobookshelf",
                  "-derivedDataPath", ".build/DerivedData"]
        destination = ["-destination", "platform=iOS Simulator,id=UDID", "CODE_SIGNING_ALLOWED=NO"]
        calls, _ = self.run_task("-jobs", "2")
        self.assertEqual(calls, [["test", *common, "-only-testing:AudiobookshelfUITests", *destination,
                                  "-jobs", "2"]])
        for picked in (["-only-testing:AudiobookshelfUITests/TabBarTests"], ["-only-testing", "@tests.txt"]):
            with self.subTest(picked=picked):
                calls, _ = self.run_task(*picked)
                self.assertEqual(calls, [["test", *common, *destination, *picked]])

    def test_abs_ui_action_runs_without_building_and_rejects_others(self):
        self.env["ABS_UI_ACTION"] = "test-without-building"
        calls, _ = self.run_task()
        self.assertEqual(calls[0][0], "test-without-building")
        self.env["ABS_UI_ACTION"] = "build"
        calls, result = self.run_task(expected=1)
        self.assertEqual(calls, [])
        self.assertIn("ABS_UI_ACTION must be test, test-without-building or build-for-testing", result.stderr)

    def test_abs_ui_action_builds_for_testing_with_the_test_arguments(self):
        """CI's iPad job builds with this, then tests without building with the same arguments."""
        self.env["IOS_SIMULATOR_ID"] = "IPAD-UDID"
        self.env["ABS_UI_ACTION"] = "build-for-testing"
        built, _ = self.run_task()
        self.env["ABS_UI_ACTION"] = "test-without-building"
        tested, _ = self.run_task()
        self.assertEqual(built, [["build-for-testing", "-project", "Audiobookshelf.xcodeproj", "-scheme",
                                  "Audiobookshelf", "-derivedDataPath", ".build/DerivedData",
                                  "-only-testing:AudiobookshelfUITests",
                                  "-destination", "platform=iOS Simulator,id=IPAD-UDID", "CODE_SIGNING_ALLOWED=NO"]])
        self.assertEqual(built[0][1:], tested[0][1:])


# `xcrun xcresulttool get test-results tests|build-results --path <bundle> --compact --schema-version
# 0.5.0` for scripts/test-app-failures.py: prints the bundle's tests.json, or its build.json (a
# bundle with tests.json but no build.json built without errors), or fails as for no bundle.
FAKE_APP_XCRUN = r"""
import sys
from pathlib import Path
args = sys.argv[1:]
assert args[-2:] == ["--schema-version", "0.5.0"], args
if args[:4] == ["xcresulttool", "get", "test-results", "tests"]:
    rest, name = args[4:-2], "tests.json"
else:
    assert args[:3] == ["xcresulttool", "get", "build-results"], args
    rest, name = args[3:-2], "build.json"
assert rest[0] == "--path" and rest[2:] == ["--compact"], args
bundle = Path(rest[1])
if (bundle / name).exists():
    sys.stdout.write((bundle / name).read_text())
elif name == "build.json" and (bundle / "tests.json").exists():
    sys.stdout.write('{"errors": []}')
else:
    sys.exit("error: not a result bundle")
"""


def load_app_failures():
    """The script as a module, so a test can lower its limits; without writing scripts/__pycache__."""
    spec = importlib.util.spec_from_file_location("test_app_failures", ROOT / "scripts/test-app-failures.py")
    module = importlib.util.module_from_spec(spec)
    with mock.patch.object(sys, "dont_write_bytecode", True):
        spec.loader.exec_module(module)
    return module


class AppTestFailureTests(unittest.TestCase):
    """ci.yml reports and uploads a failed test:app run's results, and only then (#856)."""

    workflow = (ROOT / ".github/workflows/ci.yml").read_text()

    def step(self, name):
        match = re.search(rf"(?ms)^      - name: {re.escape(name)}\n(.*?)(?=^      - name: |\Z)", self.workflow)
        self.assertIsNotNone(match, name)
        return match.group(1)

    def test_the_workflow_reports_and_uploads_only_a_failed_test_app_run(self):
        test = self.step("Test app on macOS")
        self.assertIn("        id: test-app\n", test)
        self.assertIn("rm -rf .build/test-app .build/test-app-results\n", test)
        self.assertIn("mise run test:app -- -resultBundlePath .build/test-app/Tests.xcresult\n", test)
        report = self.step("Report the failed app tests")
        upload = self.step("Upload the app test results")
        for step in (report, upload):
            self.assertIn("        if: failure() && steps.test-app.outcome == 'failure'\n", step)
        self.assertIn("python3 scripts/test-app-failures.py .build/test-app/Tests.xcresult "
                      ".build/test-app-results\n", report)
        self.assertLess(self.workflow.index("- name: Test app on macOS"),
                        self.workflow.index("- name: Report the failed app tests"))
        self.assertLess(self.workflow.index("- name: Report the failed app tests"),
                        self.workflow.index("- name: Upload the app test results"))
        # Pinned to a full commit, the same one ui-tests.yml uses.
        pin = re.search(r"uses: (actions/upload-artifact@[0-9a-f]{40}) # v\S+\n", upload)
        self.assertIsNotNone(pin, upload)
        self.assertIn(pin.group(0), (ROOT / ".github/workflows/ui-tests.yml").read_text())
        self.assertIn("name: test-app-attempt-${{ github.run_attempt }}\n", upload)
        self.assertIn("path: .build/test-app-results/\n", upload)
        self.assertIn("retention-days: 7\n", upload)
        # Nothing else in the job uploads, so a passing run uploads nothing.
        self.assertEqual(self.workflow.count("actions/upload-artifact@"), 1)

    @unittest.skipUnless(shutil.which("mise"), "needs mise")
    def test_test_app_passes_extra_arguments_to_xcodebuild(self):
        """ci.yml's -resultBundlePath reaches xcodebuild through the real `mise run test:app --`."""
        with tempfile.TemporaryDirectory(prefix="test-app-task.") as directory:
            root = Path(directory)
            shutil.copy(ROOT / "mise.toml", root / "mise.toml")
            (root / "xcodebuild").write_text(f"#!{sys.executable}\n" + FAKE_XCODEBUILD)
            (root / "xcodebuild").chmod(0o700)
            env = dict(os.environ, CASE_ROOT=str(root), PATH=str(root) + os.pathsep + os.environ["PATH"],
                       MISE_TRUSTED_CONFIG_PATHS=str(root), MISE_TASK_RUN_AUTO_INSTALL="false")
            result = subprocess.run(["mise", "run", "test:app", "--", "-resultBundlePath",
                                     ".build/test app/Tests.xcresult"],
                                    env=env, cwd=root, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calls = [json.loads(line) for line in (root / "xcodebuild.jsonl").read_text().splitlines()]
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][:2], ["test", "-project"])
        self.assertIn("-skip-testing:AudiobookshelfUITests", calls[0])
        self.assertEqual(calls[0][-2:], ["-resultBundlePath", ".build/test app/Tests.xcresult"])

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="test-app-failures.")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        binaries = self.root / "bin"
        binaries.mkdir()
        (binaries / "xcrun").write_text(f"#!{sys.executable}\n" + FAKE_APP_XCRUN)
        (binaries / "xcrun").chmod(0o700)
        self.summary = self.root / "summary.md"
        patcher = mock.patch.dict(os.environ, {"PATH": str(binaries) + os.pathsep + os.environ["PATH"],
                                               "GITHUB_STEP_SUMMARY": str(self.summary)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.module = load_app_failures()
        self.bundle = self.root / "test-app/Tests.xcresult"
        self.out = self.root / "results"

    def run_report(self, tests=None, build=None):
        if tests is not None or build is not None:
            self.bundle.mkdir(parents=True)
        if tests is not None:
            (self.bundle / "tests.json").write_text(tests if isinstance(tests, str) else json.dumps(tests))
        if build is not None:
            (self.bundle / "build.json").write_text(json.dumps(build))
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = self.module.main([str(self.bundle), str(self.out)])
        self.assertEqual(status, 0)
        return output.getvalue()

    def assert_commands_stopped(self, log, markdown):
        """The log has `markdown` between ::stop-commands::<token> and ::<token>::, and no other command."""
        match = re.fullmatch(r"((?:::warning::[^\n]*\n)*)::stop-commands::([0-9a-f]{32})\n(.*)::\2::\n",
                             log, re.S)
        self.assertIsNotNone(match, log)
        self.assertEqual(match.group(3), markdown)

    def unit_tests(self, *suites):
        tree = report(*suites, bundle="AudiobookshelfTests")
        tree["testNodes"][0]["children"][0]["nodeType"] = "Unit test bundle"
        return tree

    def swift_testing_failure(self):
        arguments = {"nodeType": "Arguments", "name": "value: 2", "result": "Failed", "children": [
            {"nodeType": "Failure Message", "name": "Expectation failed: (count → 1) == 2"}]}
        parameterized = case("parameterized(value:)", "Failed", [arguments])
        flaky = case("testFlaky()", "Failed", [repetition("First Run", "Failed", "first ``` fence"),
                                               repetition("Retry 1", "Failed", "second")])
        return self.unit_tests(suite("PlayerTests", parameterized, case("passes()")), suite("OtherTests", flaky))

    def test_each_failed_tests_issues_go_to_the_log_summary_and_artifact(self):
        log = self.run_report(self.swift_testing_failure())
        markdown = (self.out / "failures.md").read_text()
        self.assert_commands_stopped(log, markdown)
        self.assertEqual(self.summary.read_text(), markdown)
        self.assertIn("## App test failures (2)\n", markdown)
        self.assertIn("### `AudiobookshelfTests/PlayerTests/parameterized(value:)`\n", markdown)
        self.assertIn("```text\nExpectation failed: (count → 1) == 2\n```\n", markdown)
        self.assertIn("### `AudiobookshelfTests/OtherTests/testFlaky()`\n", markdown)
        self.assertIn("````text\nfirst ``` fence\n````\n", markdown)
        self.assertIn("```text\nsecond\n```\n", markdown)
        self.assertNotIn("passes()", markdown)
        self.assertEqual(json.loads((self.out / "tests.json").read_text()), self.swift_testing_failure())
        # Small enough, so the bundle itself is uploaded.
        self.assertTrue((self.out / "Tests.xcresult/tests.json").exists())
        self.assertFalse(self.bundle.exists())

    def test_failure_text_cant_run_workflow_commands(self):
        message = "boom\n::error::not a command\n::add-mask::x"
        log = self.run_report(self.unit_tests(suite("Tests", case("a()", "Failed", [
            {"nodeType": "Failure Message", "name": message}]))))
        markdown = (self.out / "failures.md").read_text()
        self.assertIn(message, markdown)
        self.assert_commands_stopped(log, markdown)
        # Warnings are one escaped line.
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.module.warn("100% bad\r\n::error::x")
        self.assertEqual(output.getvalue(), "::warning::100%25 bad%0D%0A::error::x\n")

    def test_backticks_in_test_names_stay_code(self):
        markdown = self.run_report(self.unit_tests(suite("Tests", case("`odd` name()", "Failed"))))
        self.assertIn("### ``AudiobookshelfTests/Tests/`odd` name()``\n", markdown)
        self.assertEqual(self.module.code("`edge`"), "`` `edge` ``")
        self.assertIn("```text\n(no issue recorded)\n```\n", markdown)

    def test_failures_outside_a_test_and_long_messages_are_reported(self):
        tree = self.unit_tests(suite("Tests"))
        tree["testNodes"][0]["children"][0]["children"].append(
            {"nodeType": "Failure Message", "name": "x" * (self.module.MAX_MESSAGE + 5)})
        tree["testNodes"].append({"nodeType": "Failure Message", "name": "The test runner crashed"})
        markdown = self.run_report(tree)
        self.assertIn("### `AudiobookshelfTests`\n", markdown)
        self.assertIn("x" * self.module.MAX_MESSAGE + "\n… (5 more characters)\n", markdown)
        self.assertIn("### `(test plan)`\n\n```text\nThe test runner crashed\n```\n", markdown)

    def test_issues_per_test_and_the_whole_report_are_capped(self):
        issues = [{"nodeType": "Failure Message", "name": f"issue {index}"} for index in range(8)]
        markdown = self.run_report(self.unit_tests(suite("Tests", case("a()", "Failed", issues))))
        self.assertIn("issue 4\n", markdown)
        self.assertNotIn("issue 5\n", markdown)
        self.assertIn("\n… and 3 more issues; see tests.json in the artifact.\n", markdown)
        # The whole report stays under MAX_REPORT, however many tests fail.
        self.assertEqual(self.module.MAX_REPORT, 64 * 1024)
        self.out = self.root / "results-2"
        many = [case(f"test{index}()", "Failed", [{"nodeType": "Failure Message", "name": "y" * 3000}])
                for index in range(100)]
        markdown = self.run_report(self.unit_tests(suite("Tests", *many)))
        markdown = (self.out / "failures.md").read_text()
        self.assertLessEqual(len(markdown), self.module.MAX_REPORT)
        shown = markdown.count("\n### ")
        self.assertGreater(shown, 10)
        self.assertIn(f"\n… and {100 - shown} more failed tests; see tests.json in the artifact.\n", markdown)
        self.assertEqual(self.summary.read_text().count("## App test failures"), 2)

    def test_oversized_tests_json_is_replaced_by_valid_truncated_json(self):
        self.module.MAX_JSON_BYTES = 6000
        self.module.MAX_BUNDLE_BYTES = 10  # So the artifact has only the JSON and failures.md.
        many = [case(f"test{index}()", "Failed", [{"nodeType": "Failure Message", "name": "z" * 1000}])
                for index in range(20)]
        tree = self.unit_tests(suite("Tests", *many))
        markdown = self.run_report(tree)
        written = (self.out / "tests.json").read_text()
        self.assertLessEqual(len(written.encode()), self.module.MAX_JSON_BYTES)
        data = json.loads(written)
        self.assertIs(data["truncated"], True)
        self.assertEqual(data["originalBytes"], len(json.dumps(tree).encode()))
        kept = data["failedTests"]
        self.assertGreater(len(kept), 0)
        self.assertLess(len(kept), 20)
        self.assertEqual(data["omitted"], 20 - len(kept))
        self.assertEqual(kept[0], {"test": "AudiobookshelfTests/Tests/test0()", "issues": ["z" * 1000],
                                   "omittedIssues": 0})
        self.assertIn(f"tests.json (0 MB) is over 0 MB, so the artifact's copy is truncated: it keeps "
                      f"{len(kept)} of its 20 failedTests.\n", markdown)
        self.assertIn("truncated", (self.out / "failures.md").read_text())
        self.assertFalse((self.out / "Tests.xcresult").exists())
        # The whole artifact is bounded: the JSON budget, the build JSON (small here) and the report.
        total = sum(path.stat().st_size for path in self.out.rglob("*") if path.is_file())
        self.assertLessEqual(total, 2 * self.module.MAX_JSON_BYTES + self.module.MAX_REPORT + 1024)

    def test_oversized_unreadable_or_build_json_is_replaced_by_valid_truncated_json(self):
        self.module.MAX_JSON_BYTES = 1400
        self.run_report("x" * 1500)
        data = json.loads((self.out / "tests.json").read_text())
        self.assertEqual(data, {"truncated": True, "originalBytes": 1500, "unreadable": True})
        self.out = self.root / "results-2"
        build = {"errors": [{"issueType": "Error", "message": f"error {index} " + "e" * 100}
                            for index in range(10)]}
        markdown = self.run_report(self.unit_tests(), build)
        self.assertIn("No test failed; the build reported 10 errors.\n", markdown)
        data = json.loads((self.out / "build-results.json").read_text())
        self.assertIs(data["truncated"], True)
        self.assertEqual(data["originalBytes"], len(json.dumps(build).encode()))
        self.assertEqual(data["errors"], build["errors"][:len(data["errors"])])
        self.assertGreater(len(data["errors"]), 0)
        self.assertLessEqual(len((self.out / "build-results.json").read_bytes()), self.module.MAX_JSON_BYTES)
        self.assertEqual(data["omitted"], 10 - len(data["errors"]))
        self.assertIn("build-results.json (0 MB) is over 0 MB, so the artifact's copy is truncated", markdown)

    def test_a_bundle_over_the_limit_isnt_uploaded_but_its_tests_are(self):
        self.module.MAX_BUNDLE_BYTES = 10
        markdown = self.run_report(self.swift_testing_failure())
        self.assertIn("is over 0 MB, so only its JSON is uploaded.\n", markdown)
        self.assertTrue(self.bundle.exists())
        self.assertFalse((self.out / "Tests.xcresult").exists())
        self.assertTrue((self.out / "tests.json").exists())

    def test_build_errors_are_reported_when_no_test_failed(self):
        build = {"errors": [{"issueType": "Swift Compiler Error", "message": "cannot find 'x' in scope",
                             "targetName": "Audiobookshelf", "sourceURL": "file:///A.swift#L1"}]}
        markdown = self.run_report(self.unit_tests(), build)
        self.assertIn("No test failed; the build reported 1 errors.\n", markdown)
        self.assertIn("### `Audiobookshelf`\n\n```text\ncannot find 'x' in scope\nfile:///A.swift#L1\n```\n",
                      markdown)
        self.assertTrue((self.out / "build-results.json").exists())

    def test_a_missing_or_unreadable_bundle_is_reported_without_failing(self):
        self.assertIn("No result bundle at `", self.run_report())
        self.assertIn("test:app stopped before xcodebuild ran", self.run_report())
        self.assertIn("Couldn't read the tests", self.run_report("not json"))
        self.assertTrue((self.out / "Tests.xcresult").exists())
        # A directory xcresulttool can't read.
        self.bundle.mkdir(parents=True)
        self.out = self.root / "results-2"
        log = self.run_report()
        self.assertIn("::warning::xcresulttool couldn't read", log)
        self.assertIn("Couldn't read the tests", log)

    def test_a_run_without_a_failed_test_or_build_error_says_so(self):
        self.assertIn("records no failed test or issue", self.run_report(report(suite("Tests", case("a()")))))


if __name__ == "__main__":
    unittest.main(verbosity=2)
