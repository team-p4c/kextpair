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

KEXTPair opens two Kernel Debug Kits (KDKs), lists the KEXTs both builds contain, and extracts the ones you select with their dSYM or symbol table. It reads only the parts of each KDK it needs. Nothing is installed or mounted, and no KDK is downloaded in full. In testing, two KEXTs took 4 to 11 seconds.

## Install

KEXTPair needs macOS 12 or later.

1. Download `KEXTPair-<version>.dmg` from [Releases](../../releases) and drag KEXTPair to Applications.
2. The app is not notarized. On macOS 15 or later, open it once, then click **Open Anyway** in **System Settings › Privacy & Security**. On macOS 12 to 14, Control-click the app and choose **Open**.

## Use

1. Choose the vulnerable build and the patched build, then click **Prepare Pair**.
2. Select KEXTs. Press ⌘F to search.
3. Choose an output folder and click **Extract**.

**Automatic** architecture picks `arm64e`, then `arm64`, then `x86_64`. Choose `x86_64` for the Intel slice.

For one KEXT, the output is:

```text
output/
├── manifest.json
├── before/
│   ├── IOHIDFamily.arm64e
│   ├── IOHIDFamily.dSYM.arm64e
│   └── manifest.json
└── after/
    └── …
```

Several KEXTs get numbered folders, such as `01-IOHIDFamily/`. Each `manifest.json` records the builds, the KDK source, the architecture, and the UUIDs.

| Badge | You get |
| --- | --- |
| dSYM | The binary and its dSYM. Extraction fails if their UUIDs differ. |
| Symbols only | The binary and `*.symbols.txt`, its symbol table in `nm` format. |
| Mixed | One build has a dSYM and the other does not. |

## Where KDKs come from

- The [Dortania KdkSupportPkg](https://github.com/dortania/KdkSupportPkg) mirror, for macOS 13 and later. It is on by default, and you can turn it off in Settings.
- Disk images from [Apple Developer Downloads](https://developer.apple.com/download/all/?q=kernel%20debug%20kit), for macOS 12 and later. Add them with ⌘O or drop them on the window. The file name must contain the version and the build, such as `Kernel_Debug_Kit_14.7.1_build_23H222.dmg`.

The app warns you when the two builds come from different macOS families, when the patched build was listed earlier, or when you pick a beta.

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

`scripts/package-release.sh` builds the release disk image and zip. If you change text in the UI, run `scripts/localize.sh` and add the Korean translation to `Localization/ko.py`.

## License

[MIT](LICENSE). KDKs are Apple software under Apple's license terms. This project does not host or redistribute them.
