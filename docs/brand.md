# Brand assets

The app icon, accent color, and logo are original artwork made for this project. They
are not the upstream Audiobookshelf logo (`static/Logo.png`). We chose a distinct mark
so the app is not confused with the official Audiobookshelf app on the App Store. The
owner can replace the artwork at any time; keep the file names below so no build
settings change.

## License

The artwork is licensed under the GNU General Public License v3.0, like the rest of the
repository (see [LICENSE](../LICENSE)).

## Mark

The default app icon is Shelf. Enso and Pages are available as alternate icons on
iOS and iPadOS. Each set includes light, dark and tinted iOS variants and macOS sizes.

## Colors

| Use | Light | Dark |
| --- | --- | --- |
| `AccentColor` | `#0E7C86` | `#4FC3CC` |

The accent stays teal on purpose so controls remain distinct from the icon. The
in-app `Logo` template image (a sound-wave over book pages) is a separate monochrome mark
and intentionally does not copy the icon artwork.

## Files

| Path | What it is |
| --- | --- |
| `Audiobookshelf/Assets.xcassets/AppIcon.appiconset` | Shelf: 1024 px light, dark and tinted iOS images plus macOS sizes |
| `Audiobookshelf/Assets.xcassets/AppIcon-Enso.appiconset` | Enso alternate icon set |
| `Audiobookshelf/Assets.xcassets/AppIcon-Pages.appiconset` | Pages alternate icon set |
| `Audiobookshelf/Assets.xcassets/AccentColor.colorset` | Global accent color (`ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME`) |
| `Audiobookshelf/Assets.xcassets/Logo.imageset/Logo.svg` | Monochrome template logo for the UI, for example `Image("Logo")` |

The app target sets `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon` and
`ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = AppIcon-Enso AppIcon-Pages`.
macOS uses the default icon; its Settings has no alternate-icon picker.

## Editing

For each icon set, replace the three 1024 × 1024 PNGs and regenerate its macOS
sizes from `AppIcon-1024.png` with `sips -z <px> <px>`. Keep each set’s
`Contents.json` and asset names in sync with its images and build settings.
