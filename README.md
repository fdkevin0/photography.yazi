# raw-preview.yazi

A [Yazi](https://yazi-rs.github.io) plugin that previews RAW image files by extracting the embedded JPEG using [ExifTool](https://exiftool.org), and displays EXIF metadata alongside the image.

## Features

- Extracts the best available embedded preview (full-size JPEG, preview, or thumbnail) from RAW files
- Displays EXIF metadata: make, model, lens, shutter speed, aperture, ISO, focal length, date, and GPS coordinates
- Caches both the preview image and metadata so repeated navigation is instant
- Supports NEF, DNG, RW2, and any format with an embedded JPEG preview

## Requirements

- [ExifTool](https://exiftool.org) must be in `$PATH`

```sh
# macOS
brew install exiftool

# Arch
pacman -S perl-image-exiftool

# Debian/Ubuntu
apt install libimage-exiftool-perl
```

## Installation

```sh
ya pack -a fdkevin0/raw-preview
```

Or clone manually:

```sh
git clone https://github.com/fdkevin0/raw-preview.yazi \
    ~/.config/yazi/plugins/raw-preview.yazi
```

## Configuration

Add to `~/.config/yazi/yazi.toml`:

```toml
[plugin]
prepend_previewers = [
    { mime = "image/tiff", run = "raw-preview" },
    { url = "*.RW2",  run = "raw-preview" },
]

prepend_preloaders = [
    { mime = "image/tiff", run = "raw-preview" },
    { url = "*.RW2",  run = "raw-preview" },
]
```

The `mime = "image/tiff"` rule covers NEF and DNG files (which Yazi detects as TIFF). The `url = "*.RW2"` rule is needed because RW2 files are not detected as TIFF.

Add additional rules for any other RAW formats you use, matched by MIME type or file extension.

## How it works

On first preview, the plugin runs ExifTool to extract the embedded JPEG and writes it to Yazi's cache directory. Metadata is extracted in a separate pass and cached alongside the image. Subsequent previews of the same file are served entirely from cache.

For RW2 files, `JpgFromRaw2` is tried first, then `JpgFromRaw`, then `ThumbnailImage`. For all other formats, `JpgFromRaw`, `PreviewImage`, and `ThumbnailImage` are tried in order.
