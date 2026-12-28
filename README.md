# photography.yazi

A unified [Yazi](https://yazi-rs.github.io) plugin for photography workflows: fast RAW/JPEG preview with EXIF overlay, full EXIF Spotter (`Tab`), RAW-aware focus-check zoom, and transactional batch renaming with automatic sidecar synchronization.

## Features

- **Fast RAW & JPEG Preview (`peek` / `preload`)**
  - Extracts the best embedded JPEG (`JpgFromRaw2` / `JpgFromRaw` / `PreviewImage` / `ThumbnailImage`) in minimal ExifTool calls instead of slow full RAW demosaicing
  - Displays configurable EXIF metadata alongside the image (make, model, lens with `LensModel → LensID → Lens` fallback, shutter speed, aperture, ISO, focal length with 35mm equivalent, orientation-aware resolution, date, GPS)
  - Automatically hides the EXIF panel on short terminal panes and truncates long values cleanly
  - Concurrency-safe unique temp files, atomic versioned `.meta` cache writes, and graceful degradation (broken/missing EXIF never blocks image display)
  - Smart orientation handling that avoids double-rotating portrait JPEGs already rotated in-camera
- **Detailed EXIF Spotter (`spot` via `Tab`)**
  - Shows extended shooting metadata (EV, exposure program, metering mode, white balance, color space, shutter count, etc.) alongside standard file info
- **Fullscreen Lightbox HUD (`plugin photography -- view`)**
  - Single-key entry into a dedicated fullscreen photo inspection mode (`rt.mgr.ratio = { 0, 0, 1 }`) with its own conflict-free single-key loop (`Layer::Which` silent capture) — no need to bind a dozen chords in `keymap.toml`
  - Top status HUD (`[pos/total]`, selection dot `●`, filename, NKSC rating/color label, compact camera/lens/exposure/ISO, zoom scale) + bottom key-hint bar, with 3 HUD modes (`compact` / `full` EXIF / `clean` photo-only) cycled via `i`
  - Instant fullscreen ↔ filmstrip (`{ 0, 1, 5 }`) layout toggle (`f`), single-key NKSC rating (`1`–`5`, `0`, `x`) and `0–9` color label picker (`c`), RAW-aware zoom (`+`/`-`/`z`), photo selection (`Space`), interactive key help (`?`), and guaranteed layout restoration on exit (`q`/`Esc`) or error
- **Native Nikon `.nksc` Rating & Color Labels (`plugin photography -- mark` & Lightbox)**
  - Pure-Lua `<1ms` reader and byte-preserving surgical patcher for Nikon NX Studio `NKSC_PARAM/<file>.nksc` sidecars (zero subprocesses, full interoperability with NX Studio)
  - Synchronizes both outer `<nine:Rating>` / `<nine:Label>` and embedded Base64 `<ast:XMLPackets>` (`<xmp:Rating>`, `<xmp:Label>`, and existing `<MicrosoftPhoto:Rating>`) while keeping `<nine:NineEdits>`, `<nine:Trim>`, GPS, and IPTC data byte-for-byte intact
  - Supports star ratings `1–5`, clear `0`, rejected `-1`, and photo color labels `0–9` (customizable label names via `nksc.labels`), written atomically via temp file + rename
  - Automatically displays active ratings and labels in Lightbox HUD, 3-pane preview, and `Tab` Spotter without adding blank rows to unrated photos
- **RAW-Aware Focus-Check Zoom (`plugin photography -- zoom`)**
  - Zooms into the center of RAW and JPEG photos (`+` / `-` / `0`) using cached full-resolution embedded JPEGs without invoking ImageMagick on raw sensor files, while preserving the bottom EXIF panel
- **Transactional Batch Rename (`plugin photography -- rename`)**
  - Single-pass batch `exiftool -j` scan across selected files (or the current directory if none are selected)
  - Brand- and media-aware naming rules out of the box:
    - **Sony** (`Make` contains `SONY`): `YYYY-MM-DD_HHMMSS_<ShutterCount>` (falls back gracefully if missing)
    - **Nikon / Panasonic / other photos**: `YYYY-MM-DD_HHMMSS_<SubSecTimeOriginal>` (falls back gracefully if missing)
    - **Videos (`.mov`, `.mp4`)**: `YYYY-MM-DD_HHMMSS` using `CreationDate → DateTimeOriginal → MediaCreateDate → CreateDate`
  - **Synchronized Sidecar Renaming**: atomically binds primary files with Nikon NX Studio (`NKSC_PARAM/<file>.nksc`) and XMP (`<file>.xmp` / `<stem>.xmp`) sidecars by default, with built-in optional DxO (`<file>.dop`) support via `rename.sidecars = { "nksc", "xmp", "dop" }` — preventing collision-counter drift or mismatched sidecars
  - **Date-Folder Grouping (`--group` / `rename.group_by_date`)**: optionally organizes renamed photos, videos, and their sidecars (including `NKSC_PARAM/*.nksc`) into date subdirectories (e.g. `2026-05-12/` or `2026/2026-05-12/`) with anti-double-nesting idempotency, destination collision pre-scanning, and transactional directory rollback
  - **RAW + JPG Pairing**: keeps same-shot RAW+JPG pairs aligned with the same collision suffix
  - **Safe by Default**: idempotent on already-renamed bursts, refuses case-colliding duplicates in the same directory and ambiguous shared sidecars, resolves rename chains and cycles without overwriting, checks target absence before both forward moves and rollbacks, supports `--dry-run`, and requires `ya.confirm` approval before modifying disk *(do not concurrently modify the target directory while batch rename runs, as Yazi `26.9.1`'s `fs.rename` overwrites on POSIX)*

## Requirements

- Yazi `>= 26.9.1`
- [ExifTool](https://exiftool.org) in `$PATH` (required)
- [ImageMagick (`magick`)](https://imagemagick.org) in `$PATH` (optional, only required for `zoom`)

```sh
# macOS
brew install exiftool imagemagick

# Arch Linux
pacman -S perl-image-exiftool imagemagick

# Debian / Ubuntu
apt install libimage-exiftool-perl imagemagick
```

## Installation

```sh
ya pkg add fdkevin0/photography
```

Or clone manually:

```sh
git clone https://github.com/fdkevin0/photography.yazi \
    ~/.config/yazi/plugins/photography.yazi
```

## Configuration

### 1. `~/.config/yazi/yazi.toml`

Match explicit photo/RAW extensions (avoid matching `mime = "image/tiff"` globally so plain `.tif`/`.tiff` images keep using Yazi's built-in image previewer):

```toml
[plugin]
prepend_previewers = [
    { url = "*.{jpg,jpeg,jpe,nef,nrw,arw,rw2,dng,cr2,cr3,raf,orf,pef}", run = "photography" },
]

prepend_preloaders = [
    { url = "*.{jpg,jpeg,jpe,nef,nrw,arw,rw2,dng,cr2,cr3,raf,orf,pef}", run = "photography" },
]

prepend_spotters = [
    { url = "*.{jpg,jpeg,jpe,nef,nrw,arw,rw2,dng,cr2,cr3,raf,orf,pef}", run = "photography" },
]
```

### 2. `~/.config/yazi/keymap.toml`

The recommended setup only needs **two** bindings — one to enter Fullscreen Lightbox HUD (which provides single-key navigation, rating/labeling, zoom, selection, and HUD toggles inside) and one for the photography action menu:

```toml
# Enter Fullscreen Lightbox HUD (j/k, 1-5/0/x, c, +/-/z, Space, i, f, ?, q/Esc inside)
[[mgr.prepend_keymap]]
on   = "P"
run  = "plugin photography -- view"
desc = "Open Photography Lightbox HUD"

# Interactive photography action menu (lightbox / mark / rename / date-group / dry-run / zoom)
[[mgr.prepend_keymap]]
on   = [ "<C-p>", "p" ]
run  = "plugin photography"
desc = "Photography menu"
```

Optional direct batch-rename or batch-mark bindings:

```toml
[[mgr.prepend_keymap]]
on   = [ "<C-p>", "r" ]
run  = "plugin photography -- rename"
desc = "Smart rename photos, videos & sidecars"

[[mgr.prepend_keymap]]
on   = [ "<C-p>", "g" ]
run  = "plugin photography -- rename --group"
desc = "Rename & group into date folders"

# Rate or label hovered photo (or all selected photos) directly:
#   plugin photography -- mark --rating=5
#   plugin photography -- mark --label=1
#   plugin photography -- mark --rating=-1 --label=0
```

#### Lightbox HUD Keybindings (`plugin photography -- view`)

| Key | Action |
| :--- | :--- |
| `j` / `↓` / `→` / `l` | Next photo |
| `k` / `↑` / `←` / `h` | Previous photo |
| `1` – `5` / `0` / `x` | Rate 1–5 stars / Clear rating / Mark rejected (`-1`) in `.nksc` |
| `c` | Open `0–9` color label picker (`0` Clear, `1` Red … `9` Pink) in `.nksc` |
| `+` / `=` / `-` / `z` | Zoom in / Zoom out / Reset zoom |
| `Space` | Toggle Yazi selection (`●` indicator in HUD) |
| `i` | Cycle HUD mode (`compact` → `full` EXIF → `clean` photo-only) |
| `f` | Toggle fullscreen (`{0, 0, 1}`) ↔ filmstrip (`{0, 1, 5}`) |
| `?` | Show interactive Lightbox keybinding help |
| `q` / `Esc` | Exit Lightbox and restore original pane layout |

### 3. `~/.config/yazi/init.lua` (Optional)

All options have sensible defaults. Call `setup()` only if you want to customize them:

```lua
require("photography"):setup {
    preview = {
        show_exif = true,
        min_image_height = 6,
        label_width = 10,
        placeholder = "—",
        gps_format = "%+.5f",
        fields = {
            "rating", "label", "make", "model", "lens", "shutter", "aperture",
            "iso", "focal", "size", "date", "gps",
        },
    },
    spot = {
        width = 64,
        height = 24,
    },
    zoom = {
        step = 0.2,
        min_level = -5,
        max_level = 10,
    },
    lightbox = {
        hud_mode = "compact",           -- "compact" | "full" | "clean"
        fullscreen_ratio = { 0, 0, 1 },
        filmstrip_ratio = { 0, 1, 5 },
        reset_zoom_on_exit = true,
    },
    nksc = {
        labels = {
            "Red", "Orange", "Yellow", "Green", "Cyan",
            "Blue", "Purple", "Magenta", "Pink",
        },
    },
    rename = {
        date_format = "%Y-%m-%d_%H%M%S",
        suffix_sep = "_",
        collision_sep = "-",
        batch_chunk_size = 200,
        sidecars = { "nksc", "xmp" }, -- extensible via sidecar_defs (e.g. Capture One, RawTherapee)
        pair_raw_jpg = true,
        group_by_date = false,        -- set true to always group into date folders on `rename`
        folder_format = "%Y-%m-%d",   -- also supports nested paths like "%Y/%Y-%m-%d"
        lowercase_ext = false,
        default_suffix = "subsec",    -- "subsec" | "shutter_count" | "none"
        brand_suffix = {
            sony = "shutter_count",
        },
    },
}
```

## Architecture

| Module | Responsibility |
| :--- | :--- |
| `main.lua` | Thin Yazi entrypoint (`setup`, `preload`, `peek`, `seek`, `spot`, `entry`) and top-level `ya.sync` bridges |
| `util.lua` | Pure path utilities and structured async Command runner |
| `config.lua` | Sendable-safe default configuration and deep-merge resolver |
| `exif.lua` | Single-pass ExifTool probe, chunked batch rename scan, preview extraction, and safe orientation check |
| `nksc.lua` | Pure-Lua Nikon `.nksc` Base64/XML codec, byte-preserving surgical patcher, atomic writer, and `mark` CLI |
| `cache.lua` | Concurrency-safe temp files, atomic versioned `.meta` persistence, and decoupled image/EXIF caching |
| `preview.lua` | Unified Previewer, Preloader, Lightbox HUD overlays, responsive EXIF/NKSC panel, and `Tab` Spotter |
| `zoom.lua` | Pure orientation-aware geometry and center-crop focus-check generator over cached full-res embedded JPEGs |
| `lightbox.lua` | Fullscreen Lightbox HUD modal controller (`Layer::Which` silent key loop, NKSC rating/label, safe cleanup) |
| `sidecar.lua` | Declarative sidecar discovery and linked target mapping (`sidecar_defs`) |
| `rename.lua` | Pure deterministic rename planner (collision/cycle/date-folder resolution) + transactional `ya.confirm` executor |

## Development & Testing

Pure-Lua unit tests cover configuration merging, EXIF normalization, double-rotation guards, declarative sidecar discovery, transactional rename planning/rollback, and strict Yazi `26.9.1` API contract checks:

```sh
lua5.4 tests/run.lua
```

## Troubleshooting

- **Stale cache after upgrading or changing config**: remove Yazi's preview cache directory (default `~/.cache/yazi`, or your configured `preview.cache_dir` in `yazi.toml`) to rebuild cached previews and `.meta` files.
- **Inspect runtime errors**: launch Yazi with debug logging enabled and inspect the log file:

```sh
YAZI_LOG=debug yazi
# Log path on Unix/macOS: ~/.local/state/yazi/yazi.log
```

## License

[MIT](LICENSE)
