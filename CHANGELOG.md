# Changelog

## 1.0.0

First release as a plugin of its own.

- Fits CBZ comics to the screen, page by page, while they download.
- Fits a `.cbz` downloaded from a book in KOReader's OPDS catalog and in OPDS Plus 1.7.0. With OPDS Plus, a missing series folder is made below the download folder when that folder exists. The download list, catalog sync and batch downloads keep the full-size file.
- With OPDS Plus, a download is fitted only when OPDS Plus itself would send your login to its address. Otherwise OPDS Plus downloads it as usual.
- "Fit to this screen" on a `.cbz` in the file manager, with a choice to keep both files or replace the original.
- One fit runs at a time; others wait in a queue. Progress can be hidden and shown again from the menu.
- A call that other plugins can use to fit a comic they download.
- Refuses redirects that change the scheme, and limits how much a crafted file can make it fetch, hold in memory or write.
- Loads its code on first use, so it adds almost nothing to KOReader's start.
