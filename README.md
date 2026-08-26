# IndexTab (macOS)

각 모니터 가장자리에 **세로 인덱스 탭 스트립**을 띄워, 그 모니터에 창을 가진 앱을 한눈에 보고
클릭 한 번으로 전환하는 macOS 유틸리티입니다. (현재 v0.1.19)

- 탭 하나 = 그 모니터에 창을 띄운 앱 하나
- 평소 28px 세로 텍스트 → 호버하면 그 탭만 105px로 펼쳐져 아이콘+이름 표시
- 좌클릭: 해당 앱의 최근 창을 앞으로 / 우클릭: 창 여러 개를 제목으로 선택
- **같은 앱이 여러 모니터에 있어도, 클릭한 모니터의 창 하나만** 앞으로 (SkyLight private API 활용)
- 모니터별 on/off, 좌우 위치 설정, 한/영 지원

## 빌드

```bash
./build.sh
```

`build/IndexTab.app` 생성. 유니버설 바이너리(arm64 + x86_64), `IndexTab Dev`로 서명.
창을 앞으로 꺼내려면 **시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용** 권한이 필요합니다.

## 구조

```
Sources/
├── main.swift           앱 진입점 (Dock 없는 accessory 앱)
├── AppDelegate.swift    메뉴바 아이콘 + 모니터별 스트립 관리
├── WindowTracker.swift  1.5초 주기 창 목록 폴링 → 모니터별 앱 스냅샷
├── IndexBar.swift       한 모니터의 스트립 창 + 탭 레이아웃/호버 애니메이션
├── WindowActivator.swift 특정 창 raise (AX + SLPS)
├── PrivateAPIs.swift    SkyLight private API 바인딩 (dlsym)
└── Settings.swift       설정 영구 저장 + 색상 팔레트
```

## 관련 저장소

- **[IndexTab-Win](https://github.com/blackcore76/IndexTab-Win)** — Windows 네이티브 버전 (C# WPF, 개발 중)
