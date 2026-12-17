<p align="center">
  <img src="Sources/KEXTPair/Resources/AppIcon.png" width="128" alt="KEXTPair 아이콘">
</p>

<h1 align="center">KEXTPair</h1>

<p align="center">
  두 macOS 빌드에서 같은 커널 확장(KEXT)을 심볼과 함께 꺼내 바로 비교할 수 있게 합니다.
  <br>
  <a href="README.md">English</a>
</p>

<p align="center">
  <img src="docs/screenshot.png" width="820" alt="두 Golden Gate 빌드를 나란히 고르고 공통 KEXT 목록을 보여 주는 KEXTPair">
</p>

KEXTPair는 Kernel Debug Kit(KDK) 두 개를 열어 두 빌드 사이에 바뀐 KEXT와 커널을 보여 주고, 선택한 항목을 dSYM이나 심볼 테이블과 함께 추출합니다. KDK에서 필요한 부분만 읽으므로 아무것도 설치하거나 마운트하지 않고, KDK 전체를 내려받지도 않습니다. 테스트에서 26B123과 26B131 사이에 바뀐 KEXT 15개를 추출하는 데 약 10초와 190 MB가 들었습니다.

## 설치

macOS 12 이상이 필요합니다.

1. [Releases](../../releases)에서 `KEXTPair-<버전>.dmg`를 받아 KEXTPair를 Applications로 끌어다 놓습니다.
2. 앱은 공증을 받지 않았습니다. macOS 15 이상에서는 한 번 열기를 시도한 뒤 **시스템 설정 › 개인정보 보호 및 보안**에서 **그래도 열기**를 클릭하세요. macOS 12부터 14까지는 앱을 Control-클릭하고 **열기**를 선택하세요.

명령줄 도구는 앱 안의 `KEXTPair.app/Contents/Helpers/kextpair`에 있습니다. Releases에는 `kextpair-cli-<버전>.zip`으로 따로 올라와 있습니다.

## 사용법

1. 취약 빌드와 패치 빌드를 고르고 **쌍 준비**를 클릭합니다.
2. KEXT를 선택합니다. 바뀐 KEXT가 있으면 **변경된 것만**이 켜지고, **변경된 것 모두 선택**으로 한 번에 고를 수 있습니다. ⌘F로 검색할 수 있습니다.
3. 출력 폴더를 고르고 **추출**을 클릭합니다.

각 행에는 바이너리가 어떻게 바뀌었는지 표시합니다. 각 빌드의 서명된 BOM에 기록된 크기와 CRC로 판단합니다.

| 상태 | 뜻 |
| --- | --- |
| 변경됨 | 두 빌드의 바이너리가 다릅니다. |
| 동일 | 두 빌드의 바이너리 크기와 CRC가 같습니다. |
| 추가됨, 제거됨 | 한 빌드에만 있어서 쌍으로 추출할 수 없습니다. |

release 커널은 KEXT 위의 별도 그룹에 칩마다 하나씩 나오고, 이 Mac용 커널에는 표시가 붙습니다. 커널은 크기가 커서 **변경된 것 모두 선택**에 포함하지 않습니다.

아키텍처를 **자동**으로 두면 KEXT마다 `arm64e`, `arm64`, `x86_64` 순서로 고릅니다. 아키텍처를 직접 고르면 그 슬라이스가 없는 KEXT는 건너뛰고 결과에 이름을 남깁니다.

KEXTPair는 출력 폴더, 베타 보기 설정, 마지막으로 준비한 쌍, 추가한 디스크 이미지를 기억합니다.

## 출력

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

바이너리는 고른 아키텍처의 단일 슬라이스이고, 그 옆에 실제 dSYM 번들을 두므로 lldb, IDA, Ghidra가 바로 찾습니다. dSYM이 없는 KEXT는 그 대신 심볼 테이블을 `nm` 형식으로 적은 `<이름>.symbols.txt`를 받습니다. 각 `manifest.json`에는 빌드, KDK 출처, 아키텍처, UUID를 기록합니다. `index.json`에는 쌍 폴더의 모든 항목과 상태, 아키텍처, UUID, 그리고 건너뛴 KEXT를 기록합니다. 같은 폴더에 나중에 추출한 항목도 여기에 더해집니다.

## 명령줄

```sh
kextpair list --betas
kextpair changed 26B123 26B131
kextpair extract 26B123 26B131 --changed --kernel auto --out diffs
kextpair extract KDK_A.dmg KDK_B.dmg --kext IOHIDFamily --arch x86_64 --out diffs --json
```

빌드 자리에는 미러의 빌드 ID나 KDK 디스크 이미지 경로를 씁니다. `--json`을 붙이면 결과를 JSON으로 출력합니다. 종료 상태는 성공이면 0, 오류면 1, 사용법 오류면 2, 일부 KEXT를 건너뛰었으면 3입니다. 모든 옵션은 `kextpair help`로 볼 수 있습니다.

## KDK를 받는 곳

- [Dortania KdkSupportPkg](https://github.com/dortania/KdkSupportPkg) 미러. macOS 13 이상을 다룹니다. 기본으로 켜져 있고 설정에서 끌 수 있습니다.
- [Apple Developer Downloads](https://developer.apple.com/download/all/?q=kernel%20debug%20kit)에서 받은 디스크 이미지. macOS 12 이상을 쓸 수 있습니다. ⌘O로 추가하거나 창에 끌어다 놓으세요. 버전과 빌드는 패키지에서 읽으므로 파일 이름은 상관없습니다.

두 빌드의 macOS 계열이나 빌드 계열이 다르거나 베타를 고르면 앱이 경고합니다. 26B7124 같은 빌드는 특정 기기용 계열에 속하고, 이런 계열과 기본 계열 사이에서는 거의 모든 KEXT가 다릅니다. 앱은 처음에 한 계열의 가장 최신 빌드 두 개를 고릅니다.

## 검증

앱은 패키지를 읽기 전에 서명의 인증서 체인이 Apple Software Update Certification Authority를 거쳐 Apple Root CA로 이어지는지 확인합니다. 그다음 추출한 파일마다 서명된 BOM에 기록된 크기와 CRC가 맞는지 확인합니다. CRC는 손상을 잡아내지만 암호학적 검증은 아닙니다. 앱이 Payload 전체를 받지 않아서 전체 해시를 계산할 수 없기 때문입니다.

## 소스에서 빌드

Xcode 16 이상이 필요합니다.

```sh
git clone https://github.com/team-p4c/kextpair.git
cd kextpair
swift test
scripts/build-app.sh
```

`scripts/build-app.sh`는 앱과 `dist/kextpair`를 만듭니다. `scripts/package-release.sh`는 릴리스용 디스크 이미지와 zip을 만듭니다. UI 문구를 바꿨다면 `scripts/localize.sh`를 실행하고 `Localization/ko.py`에 한국어 번역을 추가하세요. 릴리스마다 바뀐 내용은 [CHANGELOG.md](CHANGELOG.md)에 있습니다.

## 라이선스

[MIT](LICENSE). KDK는 Apple 소프트웨어이며 Apple의 라이선스를 따릅니다. 이 프로젝트는 KDK를 호스팅하거나 재배포하지 않습니다.
