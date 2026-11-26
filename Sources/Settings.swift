import Cocoa

enum Lang {
    static let isKorean = (Locale.preferredLanguages.first ?? "en").hasPrefix("ko")
    static func t(_ ko: String, _ en: String) -> String { isKorean ? ko : en }
}

class Settings {
    static let shared = Settings()

    init() { migrateToUUIDKeys() }

    // 모니터별 설정 저장 키 — 디스플레이 UUID. displayID(1·2·3)는 재부팅 때 다른 모니터로
    // 재할당될 수 있어 설정이 엉뚱한 모니터로 옮겨가므로, 물리 모니터마다 고정인 UUID를 쓴다.
    static func key(for displayID: CGDirectDisplayID) -> String {
        guard let u = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return String(displayID) }
        return CFUUIDCreateString(nil, u) as String
    }

    // 로그용 "이름(displayID)" 표기
    static func label(_ displayID: CGDirectDisplayID) -> String {
        let name = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }?.localizedName ?? "?"
        return "\(name)(id \(displayID))"
    }

    // 1회 이전: 기존 displayID 숫자 키를 현재 연결된 모니터의 UUID 키로 옮겨 담음
    private func migrateToUUIDKeys() {
        let flag = "displayKeysUUID"
        let ud = UserDefaults.standard
        guard !ud.bool(forKey: flag) else { return }
        var map: [String: String] = [:]
        for s in NSScreen.screens {
            if let d = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                map[String(d)] = Settings.key(for: d)
            }
        }
        guard !map.isEmpty else { return }   // 화면 정보 없으면 다음 실행에 재시도
        func rekey(_ k: String) {
            guard let old = ud.dictionary(forKey: k) else { return }
            var new: [String: Any] = [:]
            for (key, v) in old { new[map[key] ?? key] = v }
            ud.set(new, forKey: k)
        }
        ["sidePerDisplay", "enabledPerDisplay", "tabScalePerDisplay", "transparentHoverPerDisplay"].forEach(rekey)
        if let order = ud.stringArray(forKey: "monitorOrder") {
            ud.set(order.map { map[$0] ?? $0 }, forKey: "monitorOrder")
        }
        ud.set(true, forKey: flag)
        Log.tracker("MIGRATE   모니터 설정 키를 displayID→UUID로 이전 \(map)")
    }

    // 모니터별 사이드 탭 위치 — displayID → onLeft(true=왼쪽, false=오른쪽)
    // 저장 안 된 모니터는 오른쪽 기본
    private let sideKey = "sidePerDisplay"

    var sidePerDisplay: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: sideKey) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: sideKey) }
    }

    func onLeft(for displayID: CGDirectDisplayID) -> Bool {
        sidePerDisplay[Settings.key(for: displayID)] ?? false
    }

    func setOnLeft(_ onLeft: Bool, for displayID: CGDirectDisplayID) {
        var d = sidePerDisplay
        d[Settings.key(for: displayID)] = onLeft
        sidePerDisplay = d
    }

    // 모니터별 활성화 여부 — 저장 안 된 모니터는 기본 켜짐
    private let enabledKey = "enabledPerDisplay"

    var enabledPerDisplay: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: enabledKey) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    func isEnabled(for displayID: CGDirectDisplayID) -> Bool {
        enabledPerDisplay[Settings.key(for: displayID)] ?? true
    }

    func setEnabled(_ enabled: Bool, for displayID: CGDirectDisplayID) {
        var d = enabledPerDisplay
        d[Settings.key(for: displayID)] = enabled
        enabledPerDisplay = d
    }

    // 앱별 색상 인덱스 (팔레트 자동 할당 결과 캐시) — bundleID → palette index
    private let colorKey = "appColorIndex"

    var appColorIndex: [String: Int] {
        get { UserDefaults.standard.dictionary(forKey: colorKey) as? [String: Int] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: colorKey) }
    }

    func colorIndex(for bundleID: String) -> Int {
        if let idx = appColorIndex[bundleID] { return idx }
        // 첫 등장 앱은 현재까지 저장된 앱 수 기준으로 다음 팔레트 색 할당
        let next = appColorIndex.count % ColorPalette.count
        var d = appColorIndex
        d[bundleID] = next
        appColorIndex = d
        return next
    }

    // 해상도별 최대 표시 앱 갯수 — 논리 세로 1080 초과면 12개, 이하면 10개
    func maxApps(for screen: NSScreen) -> Int {
        screen.frame.height > 1080 ? 12 : 10
    }

    // 모니터별 탭 크기 배율. 0 = 자동, 그 외 = 1.0/1.1/1.25/1.5
    private let scaleKey = "tabScalePerDisplay"

    var tabScalePerDisplay: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: scaleKey) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: scaleKey) }
    }

    // 저장된 원시값 (0 = 자동)
    func tabScaleRaw(for displayID: CGDirectDisplayID) -> Double {
        tabScalePerDisplay[Settings.key(for: displayID)] ?? 0
    }

    func setTabScale(_ v: Double, for displayID: CGDirectDisplayID) {
        var d = tabScalePerDisplay
        d[Settings.key(for: displayID)] = v
        tabScalePerDisplay = d
    }

    // 실제 적용 배율 — 자동이면 해상도(논리 세로)로 결정
    func tabScale(for displayID: CGDirectDisplayID, screen: NSScreen?) -> CGFloat {
        let raw = tabScaleRaw(for: displayID)
        if raw > 0 { return CGFloat(raw) }
        guard let h = screen?.frame.height else { return 1.0 }
        if h >= 2000 { return 1.5 }   // 4K 네이티브 등 (논리 세로 큼)
        if h >= 1500 { return 1.25 }
        return 1.0
    }

    static let scaleOptions: [Double] = [0.9, 1.0, 1.1, 1.25]

    // 고정 앱(런처에 항상 표시, 꺼져 있어도 불러오기 가능) — 전역 목록, bundleID 순서
    private let pinKey = "pinnedApps"

    var pinnedAppList: [String] {
        get { UserDefaults.standard.stringArray(forKey: pinKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: pinKey) }
    }

    // 모니터 번호([M#]) 사용자 지정 순서 — displayID 문자열 배열. 순수 라벨(바 위치와 무관).
    private let orderKey = "monitorOrder"
    var monitorOrder: [String] {
        get { UserDefaults.standard.stringArray(forKey: orderKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: orderKey) }
    }

    // 저장된 순서(연결된 것만) + 목록에 없는 연결 모니터는 시스템 순서로 뒤에 추가
    func orderedDisplayIDs() -> [CGDirectDisplayID] {
        let connected = NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        }
        var byKey: [String: CGDirectDisplayID] = [:]
        for d in connected { byKey[Settings.key(for: d)] = d }
        var order = monitorOrder.compactMap { byKey[$0] }
        for d in connected where !order.contains(d) { order.append(d) }
        return order
    }

    func monitorNumber(for displayID: CGDirectDisplayID) -> Int {
        (orderedDisplayIDs().firstIndex(of: displayID) ?? 0) + 1
    }

    // 번호 재지정 = 해당 위치와 스왑(맞교환). 설정창 드롭다운에서만 호출됨(자동 변경 경로 없음).
    func setMonitorNumber(_ n: Int, for displayID: CGDirectDisplayID) {
        var order = orderedDisplayIDs()
        guard let cur = order.firstIndex(of: displayID) else { return }
        let target = max(0, min(order.count - 1, n - 1))
        guard target != cur else { return }
        let otherID = order[target]
        order.swapAt(cur, target)
        monitorOrder = order.map { Settings.key(for: $0) }
        Log.tracker("MONITOR#  설정창에서 번호 변경 — \(Settings.label(displayID))를 M\(cur+1)→M\(target+1)로, \(Settings.label(otherID))를 M\(target+1)→M\(cur+1)로 스왑")
    }

    // 모니터별 표시 방식 — false = 항상 노출(기본), true = 투명 호버(엣지에 마우스 대면 나타남)
    private let transpKey = "transparentHoverPerDisplay"
    var transparentHoverPerDisplay: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: transpKey) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: transpKey) }
    }
    func transparentHover(for displayID: CGDirectDisplayID) -> Bool {
        transparentHoverPerDisplay[Settings.key(for: displayID)] ?? false
    }
    func setTransparentHover(_ v: Bool, for displayID: CGDirectDisplayID) {
        var d = transparentHoverPerDisplay
        d[Settings.key(for: displayID)] = v
        transparentHoverPerDisplay = d
    }

    // 모니터 경계 멈칫(Edge-hold) — 옆 모니터로 넘어갈 때 가장자리에 잠깐 붙잡는 시간(초, 0=끔)
    var edgeHold: Double {
        get { UserDefaults.standard.object(forKey: "edgeHold") as? Double ?? 0.2 }
        set { UserDefaults.standard.set(newValue, forKey: "edgeHold") }
    }
    // true면 탭 바가 있는 가장자리·탭 높이에서만 멈칫, false면 모니터 경계 전체
    var edgeHoldTabsOnly: Bool {
        get { UserDefaults.standard.object(forKey: "edgeHoldTabsOnly") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "edgeHoldTabsOnly") }
    }

    // 일시정지 — 켜지면 모든 사이드 탭·런처 정지(메뉴바 메뉴만 동작). 재시작해도 상태 유지.
    private let pausedKey = "paused"
    var isPaused: Bool {
        get { UserDefaults.standard.bool(forKey: pausedKey) }
        set { UserDefaults.standard.set(newValue, forKey: pausedKey) }
    }

    // 모니터별 고정 탭 — 모니터 UUID → bundleID 배열(사용자 지정 순서). 탭 바 맨 위에 항상 같은 자리로 표시.
    private let fixedKey = "fixedTabsPerDisplay"
    private var fixedTabsPerDisplay: [String: [String]] {
        get { UserDefaults.standard.dictionary(forKey: fixedKey) as? [String: [String]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: fixedKey) }
    }

    func fixedTabs(for displayID: CGDirectDisplayID) -> [String] {
        fixedTabsPerDisplay[Settings.key(for: displayID)] ?? []
    }

    private func setFixedTabs(_ list: [String], for displayID: CGDirectDisplayID) {
        var d = fixedTabsPerDisplay
        d[Settings.key(for: displayID)] = list
        fixedTabsPerDisplay = d
    }

    func addFixed(_ bundleID: String, for displayID: CGDirectDisplayID) {
        var l = fixedTabs(for: displayID)
        guard !l.contains(bundleID) else { return }
        l.append(bundleID)
        setFixedTabs(l, for: displayID)
    }

    func removeFixed(_ bundleID: String, for displayID: CGDirectDisplayID) {
        setFixedTabs(fixedTabs(for: displayID).filter { $0 != bundleID }, for: displayID)
    }

    // delta -1 = 위로, +1 = 아래로
    func moveFixed(_ bundleID: String, by delta: Int, for displayID: CGDirectDisplayID) {
        var l = fixedTabs(for: displayID)
        guard let i = l.firstIndex(of: bundleID) else { return }
        let j = i + delta
        guard j >= 0, j < l.count else { return }
        l.swapAt(i, j)
        setFixedTabs(l, for: displayID)
    }

    // 모든 모니터의 고정 탭 (런처 '꺼진 앱' 목록용)
    var allFixedBundleIDs: [String] {
        var seen = Set<String>()
        return fixedTabsPerDisplay.values.flatMap { $0 }.filter { seen.insert($0).inserted }
    }

    func isPinned(_ bundleID: String) -> Bool { pinnedAppList.contains(bundleID) }

    func addPin(_ bundleID: String) {
        var list = pinnedAppList
        if !list.contains(bundleID) { list.append(bundleID); pinnedAppList = list }
    }

    func removePin(_ bundleID: String) {
        var list = pinnedAppList
        list.removeAll { $0 == bundleID }
        pinnedAppList = list
    }
}

// 앱 배경색 팔레트 — 12색 HSL 균등 분포 (S=65%, L=45%, alpha=0.9)
// 순차 할당 시 인접 hue가 겹치지 않도록 순서를 대비 크게 재배치
enum ColorPalette {
    static let colors: [NSColor] = [
        // 순서: 0° → 120° → 240° → 30° → 150° → 270° → 60° → 180° → 300° → 90° → 210° → 330°
        // 첫 등장 앱들끼리 hue 차이 120° 이상 유지 → 뭉침 방지
        rgb(190,  40,  50),  // 0°   빨강
        rgb( 40, 190,  70),  // 120° 초록
        rgb( 55,  55, 190),  // 240° 파랑
        rgb(190, 105,  40),  // 30°  주황
        rgb( 40, 190, 145),  // 150° 틸
        rgb(140,  50, 190),  // 270° 보라
        rgb(180, 165,  30),  // 60°  황금
        rgb( 40, 165, 190),  // 180° 시안
        rgb(190,  55, 175),  // 300° 마젠타
        rgb(105, 180,  40),  // 90°  라임
        rgb( 50, 130, 200),  // 210° 스카이블루
        rgb(200,  70, 130)   // 330° 핫핑크
    ]

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(calibratedRed: CGFloat(r)/255,
                green: CGFloat(g)/255,
                blue: CGFloat(b)/255,
                alpha: 0.90)
    }

    static var count: Int { colors.count }

    static func color(at index: Int) -> NSColor {
        colors[index % count]
    }
}
