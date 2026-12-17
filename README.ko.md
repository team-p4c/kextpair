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

KEXTPair는 Kernel Debug Kit(KDK) 두 개를 열어 두 빌드에 모두 있는 KEXT 목록을 보여 주고, 선택한 KEXT를 dSYM이나 심볼 테이블과 함께 추출합니다. KDK에서 필요한 부분만 읽으므로 아무것도 설치하거나 마운트하지 않고, KDK 전체를 내려받지도 않습니다. 테스트에서 KEXT 두 개를 추출하는 데 4초에서 11초가 걸렸습니다.

## 설치

macOS 12 이상이 필요합니다.

1. [Releases](../../releases)에서 `KEXTPair-<버전>.dmg`를 받아 KEXTPair를 Applications로 끌어다 놓습니다.
2. 앱은 공증을 받지 않았습니다. macOS 15 이상에서는 한 번 열기를 시도한 뒤 **시스템 설정 › 개인정보 보호 및 보안**에서 **그래도 열기**를 클릭하세요. macOS 12부터 14까지는 앱을 Control-클릭하고 **열기**를 선택하세요.

## 사용법

1. 취약 빌드와 패치 빌드를 고르고 **쌍 준비**를 클릭합니다.
2. KEXT를 선택합니다. ⌘F로 검색할 수 있습니다.
3. 출력 폴더를 고르고 **추출**을 클릭합니다.

아키텍처를 **자동**으로 두면 `arm64e`, `arm64`, `x86_64` 순서로 고릅니다. Intel 슬라이스가 필요하면 `x86_64`를 고르세요.

KEXT 하나를 추출하면 다음과 같이 만듭니다.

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

여러 KEXT를 추출하면 `01-IOHIDFamily/`처럼 번호가 붙은 폴더가 생깁니다. 각 `manifest.json`에는 빌드, KDK 출처, 아키텍처, UUID를 기록합니다.

| 배지 | 받는 것 |
| --- | --- |
| dSYM | 바이너리와 dSYM. UUID가 다르면 추출이 실패합니다. |
| 심볼만 | 바이너리와, 심볼 테이블을 `nm` 형식으로 적은 `*.symbols.txt` |
| 혼합 | 한 빌드에만 dSYM이 있습니다. |

## KDK를 받는 곳

- [Dortania KdkSupportPkg](https://github.com/dortania/KdkSupportPkg) 미러. macOS 13 이상을 다룹니다. 기본으로 켜져 있고 설정에서 끌 수 있습니다.
- [Apple Developer Downloads](https://developer.apple.com/download/all/?q=kernel%20debug%20kit)에서 받은 디스크 이미지. macOS 12 이상을 쓸 수 있습니다. ⌘O로 추가하거나 창에 끌어다 놓으세요. 파일 이름에 `Kernel_Debug_Kit_14.7.1_build_23H222.dmg`처럼 버전과 빌드가 있어야 합니다.

두 빌드의 macOS 계열이 다르거나, 패치 빌드가 카탈로그에 더 먼저 올라왔거나, 베타를 고르면 앱이 경고합니다.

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

`scripts/package-release.sh`는 릴리스용 디스크 이미지와 zip을 만듭니다. UI 문구를 바꿨다면 `scripts/localize.sh`를 실행하고 `Localization/ko.py`에 한국어 번역을 추가하세요.

## 라이선스

[MIT](LICENSE). KDK는 Apple 소프트웨어이며 Apple의 라이선스를 따릅니다. 이 프로젝트는 KDK를 호스팅하거나 재배포하지 않습니다.
