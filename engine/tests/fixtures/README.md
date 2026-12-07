# Engine fixtures

Images for the quality, time-budget, content classification and benchmark tests.

| File | What | Source and license |
|---|---|---|
| `screenshot.png` | 2880 × 1800 (Retina 1440 × 900) screenshot-like image: wallpaper gradient, two windows, sidebar, icons, text. 2.4 MB, RGBA, opaque. | Drawn by `make-screenshot.swift` in this folder (`swift make-screenshot.swift screenshot.png`). Part of this repository. |
| `photo.png` | 1920 × 1440 photo, RGB. | "(Brom)fietsers richting Poeldijk oversteken" by Rob Koster, from Wikimedia Commons, [CC0](https://commons.wikimedia.org/wiki/File:%22(Brom)fietsers_richting_Poeldijk_oversteken%22_(10522505706).jpg). Scaled down with `sips -Z 1920 -s format png`. |
| `photo-12mp.jpg` | 4032 × 3024 iPhone 8 JPEG, Display P3, 2.5 MB. Unchanged original. | "1998 Pontiac Grand Prix, front left, 4-5-2021" from Wikimedia Commons, [CC0](https://commons.wikimedia.org/wiki/File:1998_Pontiac_Grand_Prix,_front_left,_4-5-2021.jpg). |
| `screenshots/*@1x.png`, `screenshots/*@2x.png` | Realistic screenshots for calibrating Balanced (#29): five macOS windows, each at 1x and at 2x (Retina). `settings`: a settings form with switches, popups, a slider and checkboxes (820 × 632 points). `code`: a code editor with syntax-colored Rust, line numbers and a file sidebar (900 × 712). `chart`: a Swift Charts dashboard with a line, bar and donut chart (960 × 692). `article`: a web-like article with a serif body, a quote and a drawn illustration (880 × 732). `dark`: a dark-mode file list with a sidebar (900 × 592). RGBA, opaque. 1.8 MB for all ten. | Drawn by `make-app-screenshots.swift` in this folder (`swift make-app-screenshots.swift screenshots`). It builds real AppKit and SwiftUI windows offscreen, never shows them, and draws each window, title bar included, with `cacheDisplay`; nothing is captured from the screen. The text, file names and numbers are made up: no personal data. The windows are inactive, and the rounded corners are filled with gray so every image is opaque, like a region screenshot. Fonts and controls come from the macOS that runs the script (these were drawn on macOS 27.2.1), so a rerun on another version can differ slightly. Part of this repository. |
| `photos/sky.jpg` | 1600 × 1066 beach photo, almost half of it a clear blue sky, JPEG. 0.5 MB. | "Ocean and sky at Punta Tuna Beach" by BrickLightning, from Wikimedia Commons, [CC0](https://commons.wikimedia.org/wiki/File:Punta-Tuna-Beach-Ocean-Sky.jpg). Scaled down with `sips -Z 1600 -s format jpeg -s formatOptions 85`. |
| `photos/beach.jpg` | 1280 × 960 beach photo with a cloudy sky, strongly compressed JPEG (75 KB): smooth areas in flat 8 × 8 blocks. Unchanged original. | "Beach with a cloudy blue sky" by Karthika Manikandan, from Wikimedia Commons, [CC0](https://commons.wikimedia.org/wiki/File:Beach_with_a_cloudy_blue_sky.jpg). |
| `cmyk.jpg` | 96 × 64 CMYK JPEG (Adobe marker, transform 0): color gradients and two shapes. 4 KB. For the lossless rewrite of CMYK input (#30). | Drawn by `make-cmyk.swift` in this folder (`swift make-cmyk.swift cmyk.jpg`) with Core Graphics and saved by ImageIO. Part of this repository. |
| `app/Tests/ScrunchCoreTests/Fixtures/photo.heic` | 256 × 192 HEIC in Display P3 at ImageIO's top quality, for the decoder helper's HEIC tests (#161): the app's `photo.jpg` with a red and a blue 16 × 16 square in the top corners, EXIF orientation 6, a GPS location and a lens model. 87 KB. | Drawn by `make-heic.swift` in this folder (`swift make-heic.swift photo.jpg photo.heic`, run in the app's `Fixtures` folder) with Core Graphics and saved by ImageIO. Part of this repository. |
| `mixed/*` | Screenshots and photos combined, for content classification (#6). `article-with-photo.png`: the `article` screenshot with a photo in place of its illustration (880 × 732). `card-over-photo.png`: a text-heavy white card over a photo (1200 × 800). `photo-viewer.png`: a viewer window, the photo filling most of it (960 × 760). `photo-caption.jpg`: a photo with a one-line caption over it (1200 × 900). | Drawn by `make-mixed.swift` in this folder (`swift make-mixed.swift mixed`) from `screenshots/article@1x.png` and `photo.png`. The text is made up. Part of this repository. |

## Content labels

The content classification test (`tests/content.rs`) checks each fixture against the label below. A mixed image has the label of what covers most of it; a text-heavy image is a graphic. The last column is what the classifier measures: the share of sampled pixels in the 32 most common colors (a graphic from 0.35).

| Fixture | Label | Top-32 coverage |
|---|---|---|
| `screenshots/*` (all ten) | Graphic | 0.85 to 0.98 |
| `screenshot.png` | Graphic | 0.58 |
| `mixed/article-with-photo.png` | Graphic | 0.72 |
| `mixed/card-over-photo.png` (text-heavy) | Graphic | 0.58 |
| `screenshots/{settings,code,chart}@2x.png` saved as JPEG by the engine (made in the test) | Graphic | 0.92 to 0.96 |
| `photo.png` | Photo | 0.01 |
| `photo-12mp.jpg` | Photo | 0.15 |
| `photos/sky.jpg` | Photo | 0.09 |
| `photos/beach.jpg` | Photo | 0.16 |
| `mixed/photo-viewer.png` | Photo | 0.14 |
| `mixed/photo-caption.jpg` | Photo | 0.02 |
