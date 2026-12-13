# Audiobookshelf for Apple platforms

A native SwiftUI client for a self-hosted [Audiobookshelf](https://www.audiobookshelf.org)
server, targeting iPhone, iPad, iPhone Duo, Mac, and CarPlay.
The minimum iOS, iPadOS, and macOS version is 27.0.
It requires Audiobookshelf server **2.26.0 or newer**
([ADR 0007](docs/adr/0007-streaming.md)). The owner confirmed real CarPlay
operation on 2026-12-12 ([validation](docs/carplay.md)).

> [!WARNING]
> Follow development and remaining validation on the
> [issue tracker](https://github.com/djensenius/audiobookshelf-apple/issues).
> Internal TestFlight builds exist; no public invitation has been verified.
> See the [release checklist](docs/release-checklist.md) for remaining work and
> [TestFlight workflow](https://github.com/djensenius/audiobookshelf-apple/issues/20).

## Staying signed in

See [Staying signed in](docs/staying-signed-in.md) for server session lifetimes
and how to configure a longer refresh-token lifetime.

## Technical direction

- SwiftUI app in Swift 6, with SwiftData for local storage, `URLSession` for
  networking, AVFoundation for playback, and the CarPlay framework.
- Swift Package Manager only — no CocoaPods or Capacitor.
- Xcode 27.2 with the JSON project format.
- [mise](https://mise.jdx.dev) for tools and tasks (`mise run lint`).
- Fastlane for manually triggered TestFlight builds ([docs/release.md](docs/release.md)).

## Building

On an Apple silicon Mac, install Xcode 27.2 at `/Applications/Xcode.app` and
[mise](https://mise.jdx.dev). Complete Xcode's first-launch setup and install
the iOS simulator platform in Xcode. From a clone of this repository:

```sh
mise install
mise run build:ios     # unsigned iOS Simulator build
# or: mise run build:macos  # unsigned macOS build
```

Tasks use `/Applications/Xcode.app` unless `DEVELOPER_DIR` is set. The iOS
task also builds the package for the arm64 simulator. Alternatively open
`Audiobookshelf.xcodeproj` in Xcode and build the `Audiobookshelf` scheme;
device builds require appropriate signing. For tests, lint, and contribution
guidance see [CONTRIBUTING.md](CONTRIBUTING.md).

## Relationship to upstream

This repository started from
[advplyr/audiobookshelf-app](https://github.com/advplyr/audiobookshelf-app) and keeps
its full history. The legacy Nuxt, Capacitor, and Android sources have been removed from the
tree; they remain available in git history. New
upstream changes are tracked and ported as described in
[docs/upstream-sync.md](docs/upstream-sync.md).

Contributors and coding agents should read [AGENTS.md](AGENTS.md).

## License

[GPL-3.0](LICENSE). Built on the work of the Audiobookshelf authors and
contributors — thank you to [advplyr](https://github.com/advplyr) and everyone who
has contributed to
[audiobookshelf-app](https://github.com/advplyr/audiobookshelf-app/graphs/contributors)
and [Audiobookshelf](https://github.com/advplyr/audiobookshelf).
