# mekuri

A Mac app that photographs a book as you turn its pages and produces a searchable PDF. Tested with the iOCHOW S1 USB document camera. *Mekuri* is Japanese for "page turning".

## Features

- Captures automatically when you turn a page and hold still (delay and sensitivity are adjustable)
- Splits two-page spreads, corrects skew and uneven paper color, and removes fingers caught in the frame
- Recognizes Japanese text, including vertical writing (uses the macOS Vision framework; all processing stays on your Mac)
- Exports a searchable PDF, as spreads or single pages, along with a plain text file
- Crops covers and pages without text but leaves their colors unchanged

## Requirements

- A Mac with Apple silicon, running macOS 26 or later
- Command Line Tools (the full Xcode is not needed)
- A USB camera looking straight down at a book on a black mat (only the S1 is detected automatically at present)

## Build

```sh
./build.sh
```

This creates `Mekuri.app` next to this folder. On first launch, preparing OCR can take about 30 seconds.

## Usage

1. Connect the camera, open the app, and allow camera access.
2. Open the book and start turning pages. Move on to the next page each time you hear the shutter sound.
3. Click **Export PDF**.

Scans are saved in `~/Pictures/Mekuri/`, with one folder per book. To use another folder, run `defaults write local.s1scan libraryPath /path/to/folder`. The original photos are kept, so pages can be reprocessed later. Press Space to capture manually and ⌘Z to undo the last capture.

## Source layout

- `Sources/Core.swift`: page detection, correction, OCR, and PDF output
- `Sources/Camera.swift`: camera connection and automatic capture
- `Sources/App.swift`: user interface and book management
- `reocr/`: optional command-line tool for more accurate OCR

## Known limitations

- Tested with a vertically written Japanese book. Horizontally written books, single sheets, and photo-heavy books have not been tested thoroughly.
- Covers about as dark as the black mat may not be detected.
- OCR output can contain errors. For more accurate text, see [reocr](reocr/README.md), a separate command-line tool that re-reads a finished book.

## License

[MIT License](LICENSE)

This is an unofficial project and is not affiliated with iOCHOW.
