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

An open book with headphones and a few sound-wave strokes, drawn in a Japanese ink-wash
(sumi-e / woodblock) style shared with the maintainer's other apps. The icon is a flat 1024 × 1024 raster set with three variants:

| Variant | Background |
| --- | --- |
| Light | parchment `#E8D5B7` |
| Dark | dark brown `#453316` |
| Tinted | black, light-gray linework |

## Colors

| Use | Light | Dark |
| --- | --- | --- |
| `AccentColor` | `#0E7C86` | `#4FC3CC` |

The accent stays teal on purpose so controls remain distinct from the parchment icon. The
in-app `Logo` template image (a sound-wave over book pages) is a separate monochrome mark
and intentionally does not copy the icon artwork.

## Files

| Path | What it is |
| --- | --- |
| `Audiobookshelf/Assets.xcassets/AppIcon.appiconset` | `AppIcon-1024.png`, `-dark.png`, `-tinted.png` for iOS, plus `icon_*.png` sizes for macOS |
| `Audiobookshelf/Assets.xcassets/AccentColor.colorset` | Global accent color (`ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME`) |
| `Audiobookshelf/Assets.xcassets/Logo.imageset/Logo.svg` | Monochrome template logo for the UI, for example `Image("Logo")` |

The app target sets `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`.

## Editing

Replace the three 1024 × 1024 PNGs and regenerate the macOS sizes from
`AppIcon-1024.png` with `sips -z <px> <px>`. Keep the flat background colors above so
the icon stays consistent with the owner's other apps.
