# AudiobookshelfKit

Local Swift package with the app's feature code. The app links the single
`AudiobookshelfKit` library product and imports the modules it needs.

## Modules and dependency direction

Dependencies point down only; there are no cycles.

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `ABSCore` | Models and shared utilities | — |
| `ABSAPI` | HTTP client, authentication, endpoints | ABSCore |
| `ABSRealtime` | Socket.IO real-time updates | ABSCore, ABSAPI |
| `ABSData` | SwiftData persistence | ABSCore |
| `ABSPlayback` | Playback and progress sync | ABSCore, ABSAPI, ABSData |
| `ABSDownloads` | Offline downloads | ABSCore, ABSAPI, ABSData |
| `ABSUI` | Shared SwiftUI components, design system, localized strings | ABSCore |
| `ABSAppModel` | Account and library state, routing, feature view models, realtime bridge | ABSCore, ABSAPI, ABSRealtime, ABSData, ABSPlayback, ABSDownloads |

- `ABSUI` never imports `ABSAppModel`. Shared components take plain values and
  closures.
- `ABSAppModel` never imports `ABSUI` and defines no views.
- `ABSPlayback`, `ABSDownloads`, and `ABSRealtime` don't import each other;
  `ABSAppModel` coordinates them.

See [docs/architecture.md](../../docs/architecture.md) for the full rules.

## Realtime API migration (unreleased)

The realtime credential migration is **source-breaking** for callers and custom conformers:

- `SocketClient.events` and `RealtimeConnecting.events` now yield `RealtimeSocketEvent` rather
  than `RealtimeEvent`. Read its `event`, and retain the actual connection attempt's `attemptID`.
  An authentication failure carries the credential sent by that attempt, or nil if unknown; do
  not infer either identity from the current token.
- `RealtimeConnecting` replaces `updateToken(_:)` with `updateCredential(_:)` and requires
  `isCurrentAttempt(_:)`. Its default `attemptStatus(for:)` cannot report an opening
  replacement; implement that query when the connection indicator needs that distinction.
- `RealtimeTokenSource` replaces `currentAccessToken()` and `accessToken(replacing:)` with
  `externalCredential(replacing:)`. Use `APIClient.externalCredential(replacing:)`, retaining
  the snapshot for the attempt and passing it back only after that attempt's rejection.
  `SocketClient.updateToken(_:)` remains available but clears credential identity;
  `APIClient.accessToken(replacing:)` also remains available. Token-only access cannot
  authorize identity-guarded rejection recovery.

## Resources

- `ABSUI` processes `Sources/ABSUI/Resources/`, which holds the generated
  `Localizable.xcstrings` (see [docs/localization.md](../../docs/localization.md)). The
  package's default localization is `en`.
- `ABSCoreTests`, `ABSAPITests`, and `ABSPlaybackTests` copy their `Fixtures/`
  folder; load files with
  `Bundle.module.url(forResource:withExtension:subdirectory: "Fixtures")`.

## Tests

Run `mise run test:kit` from the repository root.
