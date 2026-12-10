#!/usr/bin/env bash
# Run from the repository root under the shared Xcode build lock. This diagnostic
# uses only generated UUIDs and owns the simulator and temporary app it creates.
set -euo pipefail

mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/retention-ios.XXXXXX")
device=""
cleanup() {
  if [[ -n "$device" ]]; then
    xcrun simctl shutdown "$device" || true
    xcrun simctl delete "$device" || true
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT

app="$scratch/RetentionIOSCheck.app"
mkdir "$app"
cp scripts/retention-journal-ios-check.plist "$app/Info.plist"
xcrun --sdk iphonesimulator swiftc -j 2 -swift-version 6 -strict-concurrency=complete -parse-as-library \
  -target arm64-apple-ios27.0-simulator \
  Packages/AudiobookshelfKit/Sources/ABSAppModel/Transcription/RetentionJournal.swift \
  Packages/AudiobookshelfKit/Sources/ABSAppModel/Transcription/RetentionJournalFiles.swift \
  scripts/retention-journal-ios-check.swift -o "$app/RetentionIOSCheck"
codesign --force --sign - "$app"

name="abs-retention-824-$(uuidgen)"
device="$name" # Also clean up if create succeeded but its output was lost.
udid=$(xcrun simctl create "$name" \
  com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-27-2)
[[ "$udid" =~ ^[0-9A-Fa-f-]{36}$ ]]
device="$udid"
printf 'Owned simulator: %s\n' "$udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$app"
output=$(xcrun simctl launch --console "$udid" org.davidjensenius.retentioncheck)
printf '%s\n' "$output"
[[ "$output" == *"PASS simulator private journal protection, recovery, scoped selections and tombstone"* ]]
