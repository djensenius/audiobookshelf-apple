#!/usr/bin/env python3
"""Pure-Python controller regressions, not SwiftData/resource qualification."""

import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


SCRIPT = Path(__file__).with_name("qualify-audio-capture-metadata.py")
SPEC = importlib.util.spec_from_file_location("capture_driver", SCRIPT)
DRIVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(DRIVER)
FAKE_CLI = """
import json, os, signal, subprocess, sys, time
from pathlib import Path
root = Path(sys.argv[1])
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child_code = '''import signal, sys, time
from pathlib import Path
signal.signal(signal.SIGTERM, signal.SIG_DFL)
Path(sys.argv[1]).touch()
time.sleep(60)
'''
child = subprocess.Popen([sys.executable, '-c', child_code, str(root / 'child-ready')])
while not (root / 'child-ready').exists() and child.poll() is None: time.sleep(0.01)
(root / 'ready.json').write_text(json.dumps([os.getpid(), child.pid]))
child.wait()  # Reap the TERM-cooperating grandchild before this parent needs KILL.
time.sleep(60)
"""


def wait_file(path):
    deadline = time.monotonic() + 5
    while not path.exists():
        if time.monotonic() >= deadline:
            raise AssertionError(f"fake process did not acknowledge: {path}")
        time.sleep(0.01)


def controller(root):
    original = DRIVER.stop_owned_group
    original_spawn = DRIVER.subprocess.Popen

    def spawn(*args, **kwargs):
        child = original_spawn(*args, **kwargs)
        (root / "owned-pid").write_text(str(child.pid))
        return child

    DRIVER.subprocess.Popen = spawn

    def stop(process):
        (root / "cleaning").touch()
        original(process)

    DRIVER.stop_owned_group = stop
    with DRIVER.InterruptController() as interrupts:
        try:
            DRIVER.invoke([sys.executable, "-c", FAKE_CLI, str(root)], os.environ.copy(),
                          root / "fake.log", 30, interrupts)
            (root / "later-stage").touch()
        except DRIVER.ExperimentInterrupted as error:
            DRIVER.write_json(root / "stopped.json", {"error": str(error)})
            return 47
    return 0


class CaptureDriverTests(unittest.TestCase):
    def test_seed_log_is_outside_exact_owner_only_case(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            case = root / "bytes-524288-tracks-2-chapters-1000"
            case.mkdir()
            (case / ".owner").write_text("synthetic")
            with DRIVER.phase_log_path(root, case, "seed").open("xb"):
                self.assertEqual(sorted(p.name for p in case.iterdir()), [".owner"])
            self.assertTrue((root / f"{case.name}-seed.log").is_file())

    def test_spawn_interrupt_is_latched_cleanup_not_reentrant_and_handlers_restored(self):
        previous = {number: signal.getsignal(number) for number in (signal.SIGTERM, signal.SIGINT)}
        process = mock.Mock()
        with tempfile.TemporaryDirectory() as temporary, DRIVER.InterruptController() as interrupts:
            def spawn(*_args, **_kwargs):
                interrupts.handle(signal.SIGTERM, None)  # During Popen/assignment; must only latch.
                return process

            def stop(owned):
                self.assertIs(owned, process)
                interrupts.handle(signal.SIGINT, None)  # Must not interrupt cleanup.

            with mock.patch.object(DRIVER.subprocess, "Popen", side_effect=spawn), \
                    mock.patch.object(DRIVER, "stop_owned_group", side_effect=stop) as cleanup:
                with self.assertRaises(DRIVER.ExperimentInterrupted):
                    DRIVER.invoke(["fake"], {}, Path(temporary) / "phase.log", 1, interrupts)
                cleanup.assert_called_once_with(process)
                process.wait.assert_not_called()
        for number, handler in previous.items():
            self.assertEqual(signal.getsignal(number), handler)

    def test_sigterm_during_complete_write_records_stop_not_success(self):
        self.assert_finalization_interrupted("complete-write", signal.SIGTERM)

    def test_sigint_at_completion_print_records_stop_not_success(self):
        self.assert_finalization_interrupted("completion-print", signal.SIGINT)

    def assert_finalization_interrupted(self, boundary, number):
        """Real main/read_receipt; synthetic JSON values, never Swift/store measurements."""
        original_dump = DRIVER.json.dump
        previous = {value: signal.getsignal(value) for value in (signal.SIGTERM, signal.SIGINT)}
        invocations = []
        messages = []
        injected = []

        def interrupt():
            handler = signal.getsignal(number)
            self.assertIsInstance(handler.__self__, DRIVER.InterruptController)
            handler(number, None)  # Deliver to the actual installed non-throwing latch.
            injected.append(number)

        def dump(value, output, **kwargs):
            original_dump(value, output, **kwargs)
            if boundary == "complete-write" and Path(output.name).name == "complete.json":
                interrupt()  # File is still open inside the real write_json's context.

        def print_message(*args, **_kwargs):
            message = " ".join(str(value) for value in args)
            messages.append(message)
            if boundary == "completion-print" and message.startswith("21/21 fresh invocations completed;"):
                interrupt()

        def invoke(_command, environment, log_path, _seconds, _interrupts):
            phase = environment["ABS_AUDIO_CAPTURE_PHASE"]
            size = int(environment["ABS_AUDIO_CAPTURE_BYTES"])
            tracks = int(environment["ABS_AUDIO_CAPTURE_TRACKS"])
            invocations.append(phase)
            outcome = "seeded" if phase == "seed" else "read"
            calls = 0
            if phase == "capture":
                outcome = "limitExceeded" if size > 1_048_576 or tracks > 128 else "accepted"
                calls = int(outcome == "accepted")
            receipt = {
                "phase": phase, "buildConfiguration": "debug", "pid": 100_000 + len(invocations),
                "requestedEncodedJSONBytes": size, "generatorEncodedJSONBytes": size, "tracks": tracks,
                "chapters": int(environment["ABS_AUDIO_CAPTURE_CHAPTERS"]),
                "storeID": environment["ABS_AUDIO_CAPTURE_STORE_ID"],
                "sourcePin": environment["ABS_AUDIO_CAPTURE_SOURCE_PIN"],
                "outcome": outcome, "performCalls": calls,
            }
            if phase != "seed":
                receipt.update(elapsedSeconds=0.001, baselinePeakRSSBytes=1,
                               finalPeakRSSBytes=2, peakRSSIncreaseBytes=1)
            log_path.write_text("SYNTHETIC unit fake; no Swift process/store or resource measurement.\n")
            directory = log_path.parent / f"bytes-{size}-tracks-{tracks}-chapters-{receipt['chapters']}"
            DRIVER.write_json(directory / f"{phase}.json", receipt)
            return 900_000  # Synthetic SwiftPM parent identity, not a launched PID.

        with tempfile.TemporaryDirectory() as temporary:
            repository = Path(temporary).resolve()
            environment = {"DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
                           "ABS_AUDIO_CAPTURE_QUEUE_ADMITTED": "1"}
            with mock.patch.multiple(DRIVER, REPOSITORY=repository,
                                     PACKAGE=repository / "Packages/AudiobookshelfKit",
                                     SCRATCH=repository / ".build/swiftpm"), \
                    mock.patch.object(DRIVER.sys, "platform", "darwin"), \
                    mock.patch.object(DRIVER.sys, "argv", [str(SCRIPT), "--execute", "--source-pin", "SYNTHETIC-UNIT"]), \
                    mock.patch.dict(os.environ, environment, clear=True), \
                    mock.patch.object(DRIVER, "invoke", side_effect=invoke), \
                    mock.patch.object(DRIVER.json, "dump", side_effect=dump), \
                    mock.patch("builtins.print", side_effect=print_message):
                with self.assertRaises(DRIVER.ExperimentInterrupted):
                    DRIVER.main()  # An unhandled exception at the CLI entry point is nonzero, not success.
            roots = list((repository / ".build/audio-capture-metadata").glob("run-*"))
            self.assertEqual(len(roots), 1)
            complete = json.loads((roots[0] / "complete.json").read_text())
            stopped = json.loads((roots[0] / "stopped.json").read_text())
            self.assertEqual(len(invocations), 21)
            self.assertEqual(invocations, ["seed", "ordinary", "capture"] * 7)
            self.assertEqual(injected, [number])
            self.assertEqual(complete["status"], "observed-not-qualified")
            self.assertEqual(len(complete["receipts"]), 21)
            self.assertEqual(stopped["completedInvocations"], 21)
            self.assertIn(f"signal {number}", stopped["error"])
            completed_text = any(value.startswith("21/21 fresh invocations completed;") for value in messages)
            self.assertEqual(completed_text, boundary == "completion-print")
            self.assertTrue(any(value.startswith("STOP:") for value in messages))
        for value, handler in previous.items():
            self.assertEqual(signal.getsignal(value), handler)

    def test_sigterm_stops_owned_cli_group_before_controller_exits(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            process = subprocess.Popen([sys.executable, __file__, "--controller", str(root)],
                                       start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            owned_pid = None
            try:
                wait_file(root / "ready.json")
                owned_pid, descendant_pid = json.loads((root / "ready.json").read_text())
                self.assertEqual(os.getpgid(owned_pid), owned_pid)
                self.assertEqual(os.getpgid(descendant_pid), owned_pid)
                os.kill(process.pid, signal.SIGTERM)
                wait_file(root / "cleaning")
                os.kill(process.pid, signal.SIGINT)  # Repeated interrupt during TERM grace.
                self.assertEqual(process.wait(timeout=20), 47)
                self.assertIn("signal", json.loads((root / "stopped.json").read_text())["error"])
                self.assertFalse((root / "later-stage").exists())
                for pid in (owned_pid, descendant_pid):
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=20)
                    except subprocess.TimeoutExpired:
                        pass
                if owned_pid is None and (root / "owned-pid").exists():
                    owned_pid = int((root / "owned-pid").read_text())
                # Private fake process groups only, including on a failed assertion.
                for group in (owned_pid, process.pid if process.poll() is None else None):
                    if group is not None:
                        try:
                            os.killpg(group, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                process.wait()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--controller":
        sys.exit(controller(Path(sys.argv[2])))
    unittest.main()
