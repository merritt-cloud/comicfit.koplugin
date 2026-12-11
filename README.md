# Comic Fit

A KOReader plugin that fits CBZ comics to your screen, page by page, while they download.

Comics are often scanned at sizes far larger than an e-reader's screen. Pages then turn slowly, and a large comic may not fit on the device at all. Comic Fit fetches the comic a few pages at a time, scales each page down to the screen and saves a new CBZ. The full-size file is never stored whole on the device.

[![test](https://github.com/merritt-cloud/comicfit.koplugin/actions/workflows/test.yml/badge.svg)](https://github.com/merritt-cloud/comicfit.koplugin/actions/workflows/test.yml)

## What it needs

- KOReader. Written against KOReader v2026.07.1.
- A device with at least two cores is recommended. Comic Fit runs up to three worker processes.
- For downloads: a server that answers HTTP range requests. Comic Fit asks for parts of the file, never the whole file at once.
- CBZ files only. CBR, PDF and EPUB are left alone.

## Install

Download `comicfit.koplugin.zip` from the [releases](https://github.com/merritt-cloud/comicfit.koplugin/releases) and unzip it into `koreader/plugins/`, so that you get `koreader/plugins/comicfit.koplugin/main.lua`. Or clone the repository there:

```sh
git clone https://github.com/merritt-cloud/comicfit.koplugin.git koreader/plugins/comicfit.koplugin
```

Restart KOReader. The settings are under Tools > Comic Fit.

## How to use it

### Downloading from an OPDS catalog

Download a `.cbz` from KOReader's own OPDS catalog, or from the OPDS Plus plugin, and you get the fitted comic. Nothing else changes: other files download as usual.

- Only a download started from a book in the catalog is fitted. Comic Fit takes over a download only when its callback is the catalog browser's own `file_downloaded_callback`, the one both browsers pass for a book tapped in the catalog. Every other download goes to the browser unchanged, with the full-size file:
  - the "Download" button in the download list, whose callback removes the list entry it was tapped on;
  - downloading the whole download list, catalog sync and OPDS Plus's batch download, which pass no callback and run in a separate process, where a fit cannot run.
- Missing folders. KOReader's own catalog makes no folders, so its comics are fitted only into a folder that exists; otherwise it downloads the comic as usual. With OPDS Plus, a missing folder (a new series folder from a folder template) is made when the comic's path lies below the download folder, or below the folder the download was queued for, and that folder exists. So the first comic into a new series folder is fitted too, and a card that is not mounted gets no folder on the device. In any other case OPDS Plus downloads the comic as usual and applies its own rule.
- The download returns at once and the fit runs in the background. A small box shows its progress, with Cancel and Hide. Tools > Comic Fit > Fits in progress shows it again.
- If you close the catalog before the fit ends, a note with an Open button tells you when the comic is saved.
- If the fit fails, the comic is downloaded as it is, so you still get it. Two cases have no plain download. When there is not enough space, a plain download would not fit either. When the device goes to sleep or Wi-Fi drops, the fit pauses; download the same comic again to carry on where it stopped.
- OPDS Plus support is written against OPDS Plus 1.7.0. If a later version changes its download function, Comic Fit leaves it alone and OPDS Plus downloads as usual.
- Your login goes no further than the catalog would send it. KOReader's own catalog sends it to every download address, so its downloads are always fitted. OPDS Plus sends it only to its catalog's own server: same scheme, host and port. When OPDS Plus would not send the login to a download's address, Comic Fit does not fit that download, and OPDS Plus downloads it as usual. A download with no login is always fitted.
- To turn this off, untick "Fit comics from OPDS catalogs".

### A comic already on the device

In the file manager's folder view, long-press a `.cbz` and choose "Fit to this screen". This works whether "Fit comics to this screen when downloading" is on or off.

- The fitted copy is written next to the original as `<name> (fitted).cbz`.
- When it is done, you see both sizes and choose "Keep both" or "Replace original".
- "Replace original" renames the fitted copy to the original's name through the file manager, so history and collections follow it. It refuses while the book is open. It does not carry your reading position when KOReader's book metadata location is set to "hash", because the fitted file's contents differ from the original's.
- After "Replace original" the book keeps its old reading data, which was made for the original's pages. The page position can be off, especially with "Split wide pages" on, which adds pages.
- While it replaces, the original is set aside as `<name>.cbz.comicfit-old` (or `-2`, `-3` and so on if that name is taken) and removed once the fitted copy has its name. If something goes wrong, the original is put back; if it cannot be, a note gives the name it has now.
- If the fitted copy is not smaller than the original, it is removed and a note says the comic already fits.
- A Wi-Fi drop does not stop a local fit, and local fits waiting in the queue stay there. Sleep stops the running fit and clears the queue; fit the same file again to carry on.

OPDS and local fits wait in one queue and run one at a time, in the order you asked.

### From another plugin

KOReader puts the plugin on the UI object as `self.ui.comicfit`, in the file manager and in the reader. Another plugin can hand it a download:

```lua
local cf = self.ui.comicfit
if cf and cf:wants(filename) then     -- a .cbz, and fitting is on
    local handle = cf:fit{ url = ..., username = ..., password = ...,
        dest_path = ..., title = ..., authors = ..., series = ..., number = ...,
        on_progress = function(bytes_done, bytes_total) end,
        on_done = function(path, reason) end }
    -- handle:cancel() stops it; on_done(nil, "cancelled") follows.
    -- handle:isRunning() is true until on_done has been called.
end
```

`cf.api_version` is `1`. It goes up only when this call changes in a way that breaks a caller; a build without the field counts as 1.

`on_done` is called once, on a later tick: `(dest_path, nil)` when the fitted comic is at `dest_path`, or `(nil, reason)`. The reasons are:

| Reason | Meaning |
|---|---|
| `"cancelled"` | The caller asked. |
| `"suspended"` | The device went to sleep. Fitting the same comic again resumes. |
| `"offline"` | Wi-Fi went down. Fitting the same comic again resumes. |
| `"space"` | Not enough free space. |
| `"disabled"` | Fitting is off. |
| anything else | Fall back to a plain download. |

These calls are not queued. Fits from OPDS and local files wait while one of them runs.

Two fits for the same `dest_path` share one job. While a fit for a destination is running, a second `fit` for it returns the running job's handle and changes nothing: the second caller's `on_progress` and `on_done` are not called. Only the first caller hears how it ends.

## Settings

Tools > Comic Fit. Saved under `comicfit` in KOReader's settings, except the OPDS switch, which is saved under `comicfit_opds`.

| Setting | Values | Default |
|---|---|---|
| Fit comics to this screen when downloading | on, off | on |
| Size | Screen, 1.5 × screen, 2 × screen | Screen |
| Grayscale | on, off | on for a grayscale screen, off for a colour one |
| JPEG quality | 60 to 95 | 85 |
| Split wide pages | on, off | off |
| Reading direction for split pages | left to right, right to left | left to right |
| Fit comics from OPDS catalogs | on, off | on |

The first switch also turns off fitting from OPDS catalogs and from other plugins. "Fits in progress" shows the progress box again.

## What a fitted page is

- Each page is scaled to fit inside the screen, times the Size setting, keeping its shape. A wide page is fitted to the screen turned sideways, unless "Split wide pages" cuts it into two pages.
- A page is never made larger.
- A JPEG page that is already small enough, and needs no grayscale change, is kept as it is. Other pages are saved as JPEG.
- A page too large to decode within the plugin's memory budget (24 MB for one decoded copy) is kept as it is.
- The comic's `ComicInfo.xml` is kept.

## Work files

While a fit runs, its work files are in `koreader/cache/comicfit/`. They are removed when the fit finishes. A paused fit keeps them, so it can carry on later.

## Limits

- CBZ only.
- The server must answer HTTP range requests.
- Only downloads started from a book in the catalog are fitted. The download list, catalog sync and batch downloads are not.
- Safety limits for crafted files: a redirect may not change the scheme or the host. Comic Fit never reads far past a page's own data, never inflates more than 16 MB of one page in memory, and checks free space before it writes a large page to disk.

## Speed

On a Kindle Paperwhite 5, a 316 MB comic of 208 PNG pages became 84 MB in about 3 minutes.

## Calibre-Web

If your catalog is Calibre-Web, turn off "Embed metadata on download". With it on, the server rewrites the file for each request, and the parts Comic Fit asks for no longer match one another.

## Tests

The tests run in an Alpine container: the Lua tests under LuaJIT and Lua 5.1, the log checks in `tests/test_logs.py`, and a parse check of every Lua file. See `.github/workflows/test.yml` for the exact script.

## Licence

Copyright (C) 2026 Zachary Merritt

Comic Fit is free software: you can redistribute it and/or modify it under the terms of the GNU Affero General Public License, version 3, as published by the Free Software Foundation. See [LICENSE](LICENSE).
