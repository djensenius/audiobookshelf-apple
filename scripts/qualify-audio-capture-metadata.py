#!/usr/bin/env python3
"""Opt-in #901 experiment driver; execution requires a separate Apple-queue admission.

No build, retries, artifact removal, SQLite inspection, user store, simulator or model use.
Every SwiftPM invocation runs one filtered test in a fresh process. Test-owned
receipts (not this driver's or SwiftPM's RSS) contain the measurements.
"""

import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import uuid


REPOSITORY = Path(__file__).resolve().parent.parent
PACKAGE = REPOSITORY / "Packages/AudiobookshelfKit"
SCRATCH = REPOSITORY / ".build/swiftpm"
FILTER = "LocalAudioCaptureResourceTests/measure"
CONFIGURATIONS = (
    (524_288, 2, 1_000),
    (524_288, 128, 1_000),
    (524_288, 129, 1_000),
    (1_048_576, 2, 1_000),
    (4_194_304, 2, 10_000),
    (16_777_216, 2, 100_000),
    (67_108_864, 2, 100_000),
)
PHASE_SECONDS = 180
EXPERIMENT_SECONDS = 1_800
PREFIX = "ABS_AUDIO_CAPTURE_"


def write_json(path, value):
    with path.open("x", encoding="utf-8") as output:
        json.dump(value, output, indent=2, sort_keys=True)
        output.write("\n")


def private_directory(path):
    """Only create known children; never adopt a symlink as the artifact namespace."""
    if path.is_symlink():
        raise RuntimeError(f"symlink artifact directory refused: {path}")
    path.mkdir(mode=0o700, exist_ok=True)
    if not path.is_dir() or path.resolve() != path:
        raise RuntimeError(f"noncanonical artifact directory refused: {path}")


class ExperimentInterrupted(Exception):
    """A driver signal is a failed experiment, never permission for a later stage."""


class InterruptController:
    def __init__(self):
        self.received = None
        self.previous = {}

    def __enter__(self):
        for number in (signal.SIGTERM, signal.SIGINT):
            self.previous[number] = signal.signal(number, self.handle)
        return self

    def __exit__(self, *_):
        for number, handler in self.previous.items():
            signal.signal(number, handler)

    def handle(self, number, _frame):
        # Only latch: asynchronous exceptions can interrupt Popen assignment or
        # cleanup itself. Bounded wait slices deliver at explicit safe checkpoints.
        # Repeated signals cannot reenter cleanup or abort stopped.json writing.
        if self.received is None:
            self.received = number

    def checkpoint(self):
        if self.received is not None:
            raise ExperimentInterrupted(f"driver received signal {self.received}")


def phase_log_path(root, directory, phase):
    # Logs are run-owned siblings, never seed contents in the generated-store case.
    return root / f"{directory.name}-{phase}.log"


def stop_owned_group(process):
    # start_new_session below gives only this invocation and its descendants this
    # process group. No project-wide process matching or simulator commands.
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        pass
    # Also catch a descendant left behind after the driver itself exited.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


def invoke(command, environment, log_path, seconds, interrupts):
    with log_path.open("xb") as log:
        process = None
        try:
            interrupts.checkpoint()
            # Signal handlers never raise between OS spawn and this assignment.
            process = subprocess.Popen(
                command, cwd=REPOSITORY, env=environment, stdout=log,
                stderr=subprocess.STDOUT, start_new_session=True,
            )
            deadline = time.monotonic() + seconds
            while True:
                interrupts.checkpoint()
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired(command, seconds)
                try:
                    code = process.wait(timeout=min(0.25, remaining))
                except subprocess.TimeoutExpired:
                    continue  # Bounded cancellation polling, NOT another invocation.
                interrupts.checkpoint()
                if code != 0:
                    raise RuntimeError(f"test invocation exit {code}; see {log_path}")
                return process.pid
        except BaseException:
            if process is not None:
                stop_owned_group(process)
            raise


def read_receipt(path, phase, configuration, store_id, source_pin, driver_pid, seen_pids):
    if path.is_symlink() or not path.is_file():
        raise RuntimeError(f"missing/unsafe test-process receipt: {path}")
    receipt = json.loads(path.read_text(encoding="utf-8"))
    size, tracks, chapters = configuration
    expected = {
        "phase": phase, "buildConfiguration": "debug",
        "requestedEncodedJSONBytes": size, "generatorEncodedJSONBytes": size, "tracks": tracks,
        "chapters": chapters, "storeID": store_id, "sourcePin": source_pin,
    }
    if any(receipt.get(key) != value for key, value in expected.items()):
        raise RuntimeError(f"receipt does not match invocation: {path}")
    pid = receipt.get("pid")
    if not isinstance(pid, int) or pid <= 0 or pid == driver_pid or pid in seen_pids:
        raise RuntimeError(f"test PID not a distinct fresh child: {path}")
    seen_pids.add(pid)
    outcome = receipt.get("outcome")
    calls = receipt.get("performCalls")
    if phase == "seed":
        valid = outcome == "seeded" and calls == 0
    elif phase == "ordinary":
        valid = outcome == "read" and calls == 0
    elif size > 1_048_576 or tracks > 128:
        valid = outcome == "limitExceeded" and calls == 0
    elif size < 1_048_576:
        valid = outcome == "accepted" and calls == 1
    else:
        valid = (outcome, calls) in (("accepted", 1), ("limitExceeded", 0))
    if not valid:
        raise RuntimeError(f"unexpected outcome/perform count: {path}")
    if phase != "seed":
        for field in (
            "elapsedSeconds", "baselinePeakRSSBytes", "finalPeakRSSBytes", "peakRSSIncreaseBytes",
        ):
            value = receipt.get(field)
            if not isinstance(value, (int, float)) or value < 0:
                raise RuntimeError(f"missing/invalid {field}: {path}")
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--execute", action="store_true", help="required explicit execution acknowledgement")
    parser.add_argument("--source-pin", required=True, help="reviewed source identifier; not provenance authority")
    args = parser.parse_args()
    if not args.execute:
        parser.error("design only unless --execute is explicitly supplied after queue admission")
    if sys.platform != "darwin":
        parser.error("Darwin test-process RSS semantics only")
    if not args.source_pin or len(args.source_pin.encode("utf-8")) > 256:
        parser.error("source pin must contain 1...256 UTF-8 bytes")
    if os.environ.get("DEVELOPER_DIR") != "/Applications/Xcode.app/Contents/Developer":
        parser.error("explicit Xcode.app DEVELOPER_DIR required")
    # Caller owns the shared queue lock across the prior build, regressions and
    # this whole experiment. This acknowledgement does not verify/replace a lock.
    if os.environ.get("ABS_AUDIO_CAPTURE_QUEUE_ADMITTED") != "1":
        parser.error("parent-owned Apple queue admission acknowledgement required")

    private_directory(REPOSITORY / ".build")
    namespace = REPOSITORY / ".build/audio-capture-metadata"
    private_directory(namespace)
    run_id = str(uuid.uuid4()).upper()
    root = namespace / f"run-{run_id}"
    root.mkdir(mode=0o700)  # exclusive; never overwrite a previous experiment
    (root / ".owner").write_text(run_id, encoding="utf-8")
    command = [
        "swift", "test", "--package-path", str(PACKAGE), "--scratch-path", str(SCRATCH),
        "--skip-build", "--disable-automatic-resolution", "--filter", FILTER,
    ]
    write_json(root / "command-manifest.json", {
        "sourcePin": args.source_pin, "command": command, "configurations": CONFIGURATIONS,
        "buildConfiguration": "debug",
        "phases": ["seed", "ordinary", "capture"], "invocations": 21,
        "phaseSafetyTimeoutSeconds": PHASE_SECONDS, "experimentSafetyTimeoutSeconds": EXPERIMENT_SECONDS,
        "rssMethod": "actual test PID: Darwin getrusage(RUSAGE_SELF).ru_maxrss bytes; lifetime peaks and increase",
        "residentRSS": "not collected; baseline/final current resident bytes are unavailable, not zero",
        "cacheSemantics": "fresh test processes, shared OS/page cache not purged; ordinary always precedes capture",
        "cleanup": "no artifact removal; preserve all generated stores/WAL/logs/receipts for parent review",
        "logs": "run root/<shape>-<phase>.log; generated-store shape contains only .owner before seed",
        "cancellation": "SIGTERM/SIGINT latch; 0.25s wait checkpoints; owned group TERM, up to 10s grace, KILL",
    })
    print(f"Generated-only experiment artifacts: {root}", flush=True)
    deadline = time.monotonic() + EXPERIMENT_SECONDS
    receipts = []
    seen_pids = set()
    with InterruptController() as interrupts:
        try:
            for configuration in CONFIGURATIONS:
                interrupts.checkpoint()
                size, tracks, chapters = configuration
                directory = root / f"bytes-{size}-tracks-{tracks}-chapters-{chapters}"
                directory.mkdir(mode=0o700)
                store_id = str(uuid.uuid4()).upper()
                (directory / ".owner").write_text(store_id, encoding="utf-8")
                for phase in ("seed", "ordinary", "capture"):
                    interrupts.checkpoint()
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise RuntimeError("whole-experiment safety time limit reached")
                    environment = {key: value for key, value in os.environ.items() if not key.startswith(PREFIX)}
                    environment.update({
                        "ABS_AUDIO_CAPTURE_QUALIFICATION": "1", "ABS_AUDIO_CAPTURE_PHASE": phase,
                        "ABS_AUDIO_CAPTURE_BYTES": str(size), "ABS_AUDIO_CAPTURE_TRACKS": str(tracks),
                        "ABS_AUDIO_CAPTURE_CHAPTERS": str(chapters), "ABS_AUDIO_CAPTURE_STORE_ID": store_id,
                        "ABS_AUDIO_CAPTURE_SOURCE_PIN": args.source_pin, "ABS_AUDIO_CAPTURE_ROOT": str(root),
                        "ABS_AUDIO_CAPTURE_RUN_ID": run_id,
                    })
                    print(f"{len(receipts) + 1}/21: {phase} bytes={size} tracks={tracks} chapters={chapters}", flush=True)
                    driver_pid = invoke(command, environment, phase_log_path(root, directory, phase),
                                        min(PHASE_SECONDS, remaining), interrupts)
                    interrupts.checkpoint()
                    receipt = read_receipt(directory / f"{phase}.json", phase, configuration, store_id,
                                           args.source_pin, driver_pid, seen_pids)
                    receipts.append(receipt)
            interrupts.checkpoint()
            write_json(root / "complete.json", {"status": "observed-not-qualified", "receipts": receipts})
            interrupts.checkpoint()
            print("21/21 fresh invocations completed; no performance acceptance inferred. Parent review required.")
            # Logical completion: signals after this successful checkpoint are outside the contract.
            interrupts.checkpoint()
        except BaseException as error:
            write_json(root / "stopped.json", {"error": str(error), "completedInvocations": len(receipts)})
            print(f"STOP: preserve {root}; no retry/fallback. {error}", file=sys.stderr)
            raise


if __name__ == "__main__":
    main()
