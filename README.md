<p align="center">
  <img src="Sources/KEXTPair/Resources/AppIcon.png" width="128" alt="KEXTPair icon">
</p>

<h1 align="center">KEXTPair</h1>

<p align="center">
  Pull the same kernel extension out of two macOS builds, with its symbols, ready to diff.
  <br>
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <img src="docs/screenshot.png" width="820" alt="KEXTPair with two Golden Gate builds side by side and a list of KEXTs they share">
</p>

KEXTPair opens two Kernel Debug Kits (KDKs), shows which KEXTs and kernels changed between the builds, and extracts the ones you select with their dSYM or symbol table. It reads only the parts of each KDK it needs. Nothing is installed or mounted, and no KDK is downloaded in full. In testing, the 15 KEXTs that changed between 26B123 and 26B131 took about 10 seconds and 190 MB.

## Install

KEXTPair needs macOS 12 or later.

1. Download `KEXTPair-<version>.dmg` from [Releases](../../releases) and drag KEXTPair to Applications.
2. The app is not notarized. On macOS 15 or later, open it once, then click **Open Anyway** in **System Settings › Privacy & Security**. On macOS 12 to 14, Control-click the app and choose **Open**.

The command-line tool is inside the app at `KEXTPair.app/Contents/Helpers/kextpair`. Releases also have it on its own in `kextpair-cli-<version>.zip`.

## Use

1. Choose the vulnerable build and the patched build, then click **Prepare Pair**.
2. Select KEXTs. When any KEXT changed, **Changed only** is on and **Select All Changed** selects them all. Press ⌘F to search.
3. Choose an output folder and click **Extract**.

Each row says how its binary changed, judged by the size and CRC in each build's signed bill of materials.

| Status | Meaning |
| --- | --- |
| Changed | The binary differs between the builds. |
| Identical | The binary has the same size and CRC in both builds. |
| Added, Removed | Only one build has it, so it cannot be extracted as a pair. |

Release kernels have their own group above the KEXTs, one for each chip, and the kernel for this Mac is marked. **Select All Changed** leaves kernels out, because each one is large.

**Automatic** architecture chooses for each KEXT, first `arm64e`, then `arm64`, then `x86_64`. If you choose an architecture, the KEXTs without it are skipped and named in the result.

KEXTPair remembers the output folder, the beta setting, the last pair and the disk images you added.

## Output

```text
output/
└── 26B123-26B131/
    ├── index.json
    └── IOHIDFamily/
        ├── manifest.json
        ├── before/
        │   ├── IOHIDFamily
        │   ├── IOHIDFamily.dSYM/Contents/Resources/DWARF/IOHIDFamily
        │   └── manifest.json
        └── after/
            └── …
```

Each binary is the thin slice that was chosen, and its dSYM is a real bundle beside it, so lldb, IDA and Ghidra find it. A KEXT without a dSYM gets `<name>.symbols.txt` instead, its symbol table in `nm` format. Each `manifest.json` records the build, the KDK source, the architecture and the UUIDs. `index.json` lists every item in the pair folder with its status, architecture and UUIDs, and every KEXT that was skipped. Later extractions into the same folder are added to it.

## Command line

```sh
kextpair list --betas
kextpair changed 26B123 26B131
kextpair extract 26B123 26B131 --changed --kernel auto --out diffs
kextpair extract KDK_A.dmg KDK_B.dmg --kext IOHIDFamily --arch x86_64 --out diffs --json
```

Each build is a build ID from the mirror or the path to a KDK disk image. `--json` prints the result as JSON. The exit status is 0 on success, 1 on an error, 2 on a usage error and 3 when some KEXTs were skipped. Run `kextpair help` to see every option.

## Where KDKs come from

- The [Dortania KdkSupportPkg](https://github.com/dortania/KdkSupportPkg) mirror, for macOS 13 and later. It is on by default, and you can turn it off in Settings.
- Disk images from [Apple Developer Downloads](https://developer.apple.com/download/all/?q=kernel%20debug%20kit), for macOS 12 and later. Add them with ⌘O or drop them on the window. The version and build are read from the package, so the file name does not matter.

The app warns you when the two builds come from different macOS families or different build trains, or when you pick a beta. Builds such as 26B7124 belong to a device-specific train, and nearly every KEXT differs between such a train and the main one. By default the app picks the two newest builds of one train.

## Verification

Before the app reads a package, the package's signature must chain through Apple Software Update Certification Authority to Apple Root CA. Every extracted file must then match the size and the CRC in the package's signed bill of materials. The CRC catches corruption, but it is not a cryptographic check, because the app never downloads the whole Payload to hash it.

## Build from source

You need Xcode 16 or later.

```sh
git clone https://github.com/team-p4c/kextpair.git
cd kextpair
swift test
scripts/build-app.sh
```

`scripts/build-app.sh` writes the app and `dist/kextpair`. `scripts/package-release.sh` builds the release disk image and the zips. If you change text in the UI, run `scripts/localize.sh` and add the Korean translation to `Localization/ko.py`. See [CHANGELOG.md](CHANGELOG.md) for what changed in each release.

## License

[MIT](LICENSE). KDKs are Apple software under Apple's license terms. This project does not host or redistribute them.
