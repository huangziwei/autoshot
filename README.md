# Autoshot

Amazon locked down Kindle DRM a lot recently. A workaround is just to take screenshots of the Kindle Mac App, then do OCR. Stupid, but it works.

## How-to

Build:

```bash
swiftc -O autoshot.swift -o autoshot
```

Run:

```bash
./autoshot --key space -o ./book`
```

## Help text 

Defaults are for Japanese book, but there are many things that can be tuned:

```bash
➜  autoshot git:(main) ✗ ./autoshot -h
autoshot — capture Kindle pages as numbered PNGs

USAGE:
  autoshot [options]

OPTIONS:
  -o, --output DIR        output directory (default: ./captures)
  -n, --max-pages N       safety limit (default: 10000)
  --key KEY               advance key: right|left|pagedown|space|down (default: right)
                          use 'left' for Japanese / right-to-left books
  --settle-ms MS          ms between settle-check captures (default: 250)
  --start-delay-ms MS     pause before first capture (default: 3000)
  --max-height PX         downsample so output height ≤ PX (default: 1999, 0 to disable)
  --no-auto-crop-header   disable auto-detect of the horizontal line below
                          Kindle's book-title header (default: enabled)
  --crop-top PX           manual top crop, overrides auto-detect (default: 0)
  --crop-bottom PX        pixels to crop from the bottom (default: 0)
  --crop-left PX          pixels to crop from the left (default: 0)
  --crop-right PX         pixels to crop from the right (default: 0)
  --no-pdf                skip merging the captured PNGs into a PDF
  --pdf-path PATH         PDF output path (default: <outputDir>/book.pdf)
  --dry-run               capture page 1 only, then exit
  -h, --help              show this help

Open Kindle to the first page of the book before running. Move the mouse off
the Kindle window so the toolbar/chrome auto-hides during the start delay.
Stops automatically when two consecutive captures are identical (end of book).
```


