# reocr

An optional command-line tool that re-reads a book scanned with Mekuri more accurately. It is slower than the OCR in the app and needs Python, so it is kept separate. The original files are not modified.

It reads every page with both [NDLOCR-Lite](https://github.com/ndl-lab/ndlocr-lite) and the macOS Vision framework, then merges the two readings character by character. NDLOCR-Lite is better at Japanese, Vision at English. All processing stays on your Mac.

## Setup

Needs Python 3.13 (for example `brew install python@3.13`) in addition to the requirements of the app.

```sh
./build.sh
```

This installs NDLOCR-Lite and its dependencies into `.venv` (about 400 MB). The recognition models (about 150 MB) are downloaded from the National Diet Library on the first run.

## Usage

```sh
./reocr.sh <book folder>
```

The PDF, text and `book.json` are written to `<book folder>/再OCR/`, replacing earlier results there. The app keeps using the original reading.

- A 237-page book took about 11 minutes on an M3. If interrupted, run the same command again to continue.
- Intermediate data is kept in `work/<book folder name>/` (1 GB or more per book). Delete it if you rescan or reprocess the book.
- Pages that are mostly pictures keep the original reading.
- Environment variables: `REOCR_JOBS` (lines read at the same time, default 4), `REOCR_WORK` (work folder), `REOCR_OUT` (output folder).

## Accuracy

Character error rate against hand-made transcriptions. The pages come from three vertically written Japanese books, and some of them were used for tuning, so treat the numbers as a rough guide. Manual corrections are not included.

| Pages | App | reocr |
|---|---|---|
| Body text (7 pages) | 1.62% | 0.34% |
| Endnotes with a lot of English (2 pages) | 6.04% | 3.11% |

## Manual corrections

Fixes in `corrections/<book folder name>.json` are applied on every run, after merging:

```json
{
  "pages": {"0004-1": {"text": "...", "lines": [{"text": "...", "tl": [0.1, 0.1], "tr": [0.2, 0.1], "br": [0.2, 0.9], "bl": [0.1, 0.9]}]}},
  "edits": {"0012-2": [["old line", "new line"], ["line to delete", null]]}
}
```

- Keys are the capture number and the page within it (1 or 2). Coordinates are 0 to 1, from the top left of the page image.
- `pages` replaces a whole page. `edits` replaces single lines and takes an optional third item, `[left, top, right, bottom]`, to move the line.
- Edits whose old line is not found are listed when the tool runs.

`corrections/` and `work/` contain text and images from the books, so they are ignored by git.

## Credits

[NDLOCR-Lite](https://github.com/ndl-lab/ndlocr-lite) is published by the National Diet Library, Japan, under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). It is installed from PyPI and is not included in this repository.
