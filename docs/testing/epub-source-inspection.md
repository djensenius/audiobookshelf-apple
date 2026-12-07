# EPUB source inspection control

`EPUBReaderController.inspectCurrentSource` is an opt-in, local, rejection-only
diagnostic. It inspects at most one candidate source already held by epub.js;
it never loads a section, retains a document, returns text or CFIs, or posts a
message. All results, **including `unverified`**, deny extraction and are
transient observations, not capabilities or authorization. In particular,
`unverified` does not mean safe, visible, complete or bound to the displayed
document. Do not cache a result as authority across account, book, frame,
navigation, content, style or layout changes.

The inspection requires one displayed, attached, script-disabled frame with a
matching live view and a still-loaded candidate Section document. It rejects
ambiguous or unavailable views, known unsupported markup and exhausted or
invalid limits. It walks no more than 4,096 nodes and attributes and charges
no more than 65,536 UTF-16 units of node and attribute content. It does not
re-serialize the source. These limits apply to the inspection, not epub.js's
earlier archive parsing, and a single DOM attribute value is accessed before
its length can be charged.

epub.js may independently unload or reload the Section while its rendered
iframe survives. Its hooks also insert nodes indistinguishable from authored
nodes. Thus the diagnostic is not proof of source-to-frame integrity, style or
visibility, and it does not attempt to validate later changes to the frame.
No result proves narration identity, timing, same-edition pairing or permission
to expose data. Extraction and user-visible follow-along remain disabled.

## Standalone generated-fixture control

From the repository root on macOS, with Xcode 27.2:

```sh
scratch=$(mktemp -d "${TMPDIR:-/tmp}/abs-epub-inspect.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ABS_XCODEBUILD_JOBS=2 \
  lockf -k "${TMPDIR:-/tmp}/xbuild-${USER}.lock" \
  /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc \
  -j 2 -swift-version 6 -strict-concurrency=complete \
  -sdk /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk \
  scripts/epub-source-inspection-tests.swift \
  Audiobookshelf/Features/Reader/EPUB/EPUBSchemeHandler.swift \
  Audiobookshelf/Features/Reader/EPUB/EPUBMessageHandler.swift \
  Audiobookshelf/Features/Reader/EPUB/EPUBPageGestures.swift \
  Audiobookshelf/Features/Reader/EPUB/EPUBWebView.swift \
  AudiobookshelfTests/TinyEPUB.swift -o "$scratch/control"
"$scratch/control"
```

The control uses generated in-memory EPUBs and the actual reader scripts and
host. It substitutes timer-based animation frames for the offscreen WebKit
window. It is not a hosted app test, an iOS test, a real-rendering or
visibility proof, or a CFI round-trip test.
