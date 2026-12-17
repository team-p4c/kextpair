# Changelog

## 1.1.0

- Shows how each KEXT changed between the two builds, from the size and CRC in each signed bill of materials. **Changed only** is on when any KEXT changed, and **Select All Changed** selects them. KEXTs that only one build has are listed as added or removed.
- Lists the release kernels, marks the one for this Mac, and extracts them like KEXTs.
- Chooses the architecture for each KEXT. An explicit architecture skips the KEXTs without it and names them in the result.
- Warns when the two builds come from different build trains, and picks two builds of one train by default. The catalog date warning is gone, because mirror dates are upload dates.
- Writes `<before>-<after>/<name>/before` and `after` with a thin binary and a real dSYM bundle beside it, plus an `index.json` for the pair. Manifests are format 3.
- Extracts one KEXT at a time, so memory stays flat for large selections, and downloads about half as much for the same KEXTs. Network requests retry after timeouts, HTTP 429 and 5xx.
- Remembers the output folder, the beta setting, the last pair and added disk images. A disk image's version and build are read from its package, so any file name works.
- Adds the `kextpair` command-line tool, inside the app and as its own download.
- Fixes crashes on crafted disk images and bills of materials. The package's table of contents never loads external XML entities.

## 1.0.0

- First release. KEXTPair verifies two Kernel Debug Kits from the Dortania mirror or Apple's disk images and extracts the same KEXT from both, with its dSYM or symbol table.
