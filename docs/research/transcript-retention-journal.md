# Transcript retention journal boundary

This unwired primitive is independent of the #822 model and implements no logout,
credential binding, source leases, transcript storage, reader revocation, cleanup UI,
or playback integration. It stores only opaque UUID metadata. The future integration
must establish stable, collision-resistant UUID mappings for its account, item, episode,
and immutable candidate identities; no transcript text, audio, or credentials belong here.

## Authority and ownership

Each freshly reserved epoch has one private directory, a protected empty lock file,
and one protected authoritative state file. The state contains the exact
account/epoch/reservation UUIDs, a recovery generation, an active revision or
irreversible retired state, and sorted per-item/episode candidate UUIDs. A reserved
record represents the positively reserved, not-yet-admitted epoch. Admission and
reserved-to-retired both compare this record; an absent or unreadable file is never a
reservation. Active retirement compares the revision; selection compares both revision
and the scope's previous candidate. An unsuccessful replacement never deletes a
candidate. A tombstone is never changed back to active by this implementation.

One actor owns an epoch's advisory `flock` for its entire lifetime. A second owner gets
busy rather than sharing its lock, including across processes; another epoch has its own
lock. Operations on an owner are serialized. Blocking filesystem calls can stall the
owner, including retirement; neither the actor nor the lock makes stalled I/O
interruptible. All code with access to the private directory must obey the same locking
and never replace lock files or epoch directories. Only the configured Application
Support parent is trusted; journal-created components use descriptor-relative no-follow
opens, UUID names, owner/mode checks, and regular-file/link-count checks.

Every new owner starts without authority. `recover()` obtains the exclusive lock,
verifies and syncs the old state and its exact reservation, removes only that epoch's
abandoned staging, and atomically replaces the state with a new random generation.
Every read and write carries that generation;
after recovery, earlier queued requests are rejected. An ambiguous write clears the
owner's generation, requiring recovery before further reads or writes. A scoped ticket
also contains its revision and previous candidate; replacement, retirement, or a new
generation makes it fail revalidation. The caller must immediately deny delivery when
retirement or recovery is requested and coordinate the final ticket validation with
delivery. An already returned candidate, cached text, or open file descriptor cannot be
revoked by this journal alone.

The state uses fixed-width sorted records and a SHA-256 checksum over the entire file.
Integrity checking, lookup, and replacement use bounded buffers; disk grows with scopes,
with at most a staging copy plus one new record during a replacement. Successful
recovery removes abandoned staging under the epoch lock; without positive reservation
evidence it leaves staging untouched. No total storage quota or automatic transcript
eviction is introduced. The checksum detects accidental damage, not malicious modification or
rollback to an older, internally valid file. UUID non-reuse and filesystem integrity
are assumptions; an external monotonic authority would be needed to detect whole-file
rollback.

## Privacy and durability

The default location is the app's private `Application Support/TranscriptRetention`,
not the App Group. Its root is verified as excluded from backup; journal directories are
private, and files must be owned regular files with one link. New lock and staging files
are created empty with exclusive no-follow opens, assigned
`completeUntilFirstUserAuthentication`, and checked against both a descriptor and a
fresh URL before the first content byte. The descriptor must report Darwin class C
(3), both before and after explicitly setting that class. Existing files must also
report class C before use. The SDK exposes the fcntl operations but not the class
constants; an unexpected class fails closed.
Unsupported or unreadable protection and backup attributes fail closed. The iOS
simulator exercises these metadata checks, but does not prove a physical device's
encryption or locked-device behavior.

A replacement writes a protected same-directory staging file, requests `F_FULLFSYNC`
on it, uses `renameat`, and requests `fsync` on the containing directory. Reads used
as authority also request file and directory sync and verify the checksum. Failure of
any write, sync, or rename is indeterminate and does not authorize exposure; the next
successful recovery settles the visible state before advancing its generation.
Tests kill a generated-data child process at several write boundaries and reopen the
real files. CI's `mise run test:kit` (also part of `mise run test`) runs all 12
process-crash checks and 12 catalog process-crash checks via its `test:kit:retention-crash`
dependency before the normal package suite. This demonstrates process-death recovery, not physical power-loss
durability. The directory sync and the device/filesystem's behavior are platform
dependent; neither a successful syscall nor a simulator run proves a drive honored
power-loss ordering. If a valid older file reappears after a hardware rollback, this
store cannot detect it.

No selected candidate may be exposed until later integration has independently proven
the candidate bytes and directory entry durable and checked that the candidate is
available. Reader/cached-text revocation, credential ordering, post-logout cleanup,
user warnings, and the case where both retirement and deletion fail remain #820 work.

## Focused checks

From the repository root, under the shared Xcode build lock:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ABS_XCODEBUILD_JOBS=2 lockf -k "${TMPDIR:-/tmp}/xbuild-${USER}.lock" swift test --package-path Packages/AudiobookshelfKit --scratch-path .build/swiftpm --disable-automatic-resolution --jobs 2 --filter RetentionJournalTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ABS_XCODEBUILD_JOBS=2 lockf -k "${TMPDIR:-/tmp}/xbuild-${USER}.lock" mise run test:kit:retention-crash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ABS_XCODEBUILD_JOBS=2 lockf -k "${TMPDIR:-/tmp}/xbuild-${USER}.lock" mise run test:kit:retention-ios
```

The simulator diagnostic is opt-in and creates and deletes its own simulator; it is
not a dependency of the macOS CI path. It observes metadata only, not device encryption.
