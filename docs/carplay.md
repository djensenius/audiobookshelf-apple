# CarPlay validation

The owner reported on 2026-12-03 that Apple granted the CarPlay audio entitlement
and confirmed it is enabled on the app's App ID. The iOS app uses
`Audiobookshelf/Audiobookshelf-iOS.entitlements`; the macOS entitlement file must
not contain `com.apple.developer.carplay-audio`.

A signed iOS device-target Debug build was verified at commit `b050b504`: the
app's signature and its unexpired embedded provisioning profile both contain
the CarPlay audio entitlement. This was not an installation on a physical
device. TestFlight signing and real-CarPlay behavior remain unverified
([#739](https://github.com/djensenius/audiobookshelf-apple/issues/739)).

## Signing

With an Apple Developer account signed into Xcode, check the project and build
for an iOS device:

```sh
mise run xcproj:check
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild build \
  -project Audiobookshelf.xcodeproj -scheme Audiobookshelf -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath .build/DerivedData \
  -allowProvisioningUpdates
```

`-allowProvisioningUpdates` lets Xcode communicate with Apple and create or
update signing resources. To check the result locally, verify the signature
and inspect the signed entitlements and embedded provisioning profile:

```sh
app=.build/DerivedData/Build/Products/Debug-iphoneos/Audiobookshelf.app
codesign --verify --deep --strict "$app"
codesign -d --entitlements :- "$app"
security cms -D -i "$app/embedded.mobileprovision"
```

The signed iOS app's entitlements and the embedded profile's entitlements must
both include `com.apple.developer.carplay-audio` as `true` for the expected app
ID. Do not publish the provisioning profile. For TestFlight, follow
[the release guide](release.md); a successful Debug build does not verify
distribution signing.

## Device and CarPlay checks

On a signed TestFlight build and a real CarPlay system, record the build number,
device and results on [#739](https://github.com/djensenius/audiobookshelf-apple/issues/739):

- Confirm the app appears in CarPlay; browse, play and resume.
- Check Now Playing metadata, transport, rate, chapters and sleep timer.
- Play downloaded items offline and check audio handoff to and from the phone.
- Cold-launch from CarPlay with the phone locked, including after another app
  was playing, and check CarPlay and Lock Screen state.

The broader manual checklist is tracked in
[#210](https://github.com/djensenius/audiobookshelf-apple/issues/210). Simulator
checks do not replace the physical-device and real-CarPlay checks.
