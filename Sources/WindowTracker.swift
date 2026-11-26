import Cocoa
import ApplicationServices

// 한 앱의 특정 모니터 상 상태
struct AppOnScreen {
    let bundleID: String
    let name: String
    let icon: NSImage?
    let windows: [WindowRef]      // 이 모니터에 위치한 창 목록 (z-order 상단 순)
    var lastActivated: Date       // 최근 활성화 시각 (정렬용)
    var fixed: Bool = false       // 이 모니터의 고정 탭인지
    var running: Bool = true      // 앱 실행 중인지 (고정 탭은 꺼져 있어도 표시)
    var elsewhere: [(win: WindowRef, mon: Int)] = []   // 고정 탭: 다른 모니터에 있는 이 앱 창 (끌어오기용)
}

// 창 하나에 대한 참조 정보
struct WindowRef {
    let windowID: CGWindowID      // CGWindowList의 kCGWindowNumber
    let title: String             // 창 제목 (Chrome이면 활성 탭 제목)
    let pid: pid_t
    let frame: CGRect             // 전역 좌표
}

// 각 모니터의 앱 목록 스냅샷
struct MonitorSnapshot {
    let displayID: CGDirectDisplayID
    let apps: [AppOnScreen]       // 최근 활성화 순 (최대 N개)
}

// 창-모니터 매핑을 주기적으로 갱신하는 트래커
class WindowTracker {

    var onUpdate: (([MonitorSnapshot]) -> Void)?

    private var timer: Timer?
    private var lastActivatedMap: [String: Date] = [:]  // "displayID:bundleID" → 마지막 활성 시각

    // 유휴/가림으로 온스크린 목록에서 빠진 창의 마지막 자리 캐시 (탭 깜빡임/사라짐 방지)
    private struct Placement {
        var name: String
        var icon: NSImage?
        var windows: [WindowRef]
        var lastConfirmed: Date   // 마지막으로 창 존재가 확인된 시각(온스크린 또는 AX)
    }
    private var placementCache: [String: Placement] = [:]   // "displayID:bundleID" → 자리
    private let stickyGrace: TimeInterval = 4.0             // AX 일시 실패 시 자리 유지 유예

    // 진단 로그용 상태 — 전환(등장/오프스크린/제거)만 기록해 원인 추적
    private var loggedPresent: Set<String> = []   // 직전 갱신에서 온스크린이던 키
    private var lastPid: [String: pid_t] = [:]     // 키별 마지막 pid (재시작 감지용)
    private var loggedWids: [String: Set<CGWindowID>] = [:]   // 키별 직전 창ID (창 단위 WIN+/WIN- 로그용)

    func start() {
        // 즉시 1회 갱신 후 주기 폴링
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // 즉시 1회 갱신 (설정 변경 후 1.5초 안 기다리고 바로 반영)
    func refreshNow() {
        refresh()
    }

    // 특정 앱이 특정 모니터에서 활성화됐다고 마킹 (사용자 클릭 직후 즉시 반영용)
    func markActivated(bundleID: String, displayID: CGDirectDisplayID) {
        let key = "\(displayID):\(bundleID)"
        lastActivatedMap[key] = Date()
    }

    private func refresh() {
        let snapshots = buildSnapshots()
        DispatchQueue.main.async { [weak self] in
            self?.onUpdate?(snapshots)
        }
    }

    private func buildSnapshots() -> [MonitorSnapshot] {
        // 1. 모든 화면 창 정보 수집 (z-order 순)
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowInfoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        // 1.5 전체 창 목록(onScreenOnly 없이) — windowID→frame. 유휴/가림으로 온스크린에서
        // 빠져도 창이 파괴되지 않는 한 여기 남는다 → 스티키 탭 생존 확인용(앱 종류 무관).
        var fullFrames: [CGWindowID: CGRect] = [:]
        // 화면에 안 보이는 창 후보(최소화 확인용) — pid별 (windowID, frame, CG제목)
        let onIDs = Set(windowInfoList.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        var offscreenByPid: [pid_t: [(wid: CGWindowID, frame: CGRect, name: String)]] = [:]
        if let fullList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in fullList {
                guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
                guard let wid = info[kCGWindowNumber as String] as? CGWindowID else { continue }
                guard let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
                let f = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                fullFrames[wid] = f
                if !onIDs.contains(wid), f.width >= 60, f.height >= 40,
                   let pid = info[kCGWindowOwnerPID as String] as? pid_t {
                    offscreenByPid[pid, default: []].append((wid, f, (info[kCGWindowName as String] as? String) ?? ""))
                }
            }
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let myBundleID = Bundle.main.bundleIdentifier ?? ""

        // 2. 각 창을 WindowRef로 변환하면서 화면별로 그룹핑
        // (pid → NSRunningApplication) 캐시
        var appCache: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            appCache[app.processIdentifier] = app
        }

        // displayID → bundleID → [WindowRef]
        var perDisplay: [CGDirectDisplayID: [String: [WindowRef]]] = [:]
        var appMeta: [String: (name: String, icon: NSImage?)] = [:]

        // pid별 AX 창 제목 캐시 (한 번의 스냅샷 내에서만). kCGWindowName은 화면기록
        // 권한이 없으면 비므로, 이미 가진 손쉬운 사용 권한으로 AX 제목을 우선 사용.
        var axTitleCache: [pid_t: [CGWindowID: String]] = [:]
        func axTitle(pid: pid_t, wid: CGWindowID) -> String? {
            if axTitleCache[pid] == nil { axTitleCache[pid] = fetchAXTitles(pid: pid) }
            return axTitleCache[pid]?[wid]
        }

        for info in windowInfoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != myPID else { continue }
            guard let app = appCache[pid] else { continue }
            guard app.activationPolicy == .regular else { continue }
            guard let bundleID = app.bundleIdentifier, bundleID != myBundleID else { continue }

            guard let windowID = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let frame = CGRect(x: boundsDict["X"] ?? 0,
                               y: boundsDict["Y"] ?? 0,
                               width: boundsDict["Width"] ?? 0,
                               height: boundsDict["Height"] ?? 0)

            // 너무 작은 창(툴팁 등)은 무시
            if frame.width < 60 || frame.height < 40 { continue }

            // AX 제목 우선, 없으면 kCGWindowName, 그것도 없으면 cleanTitle이 "(제목없음)"으로
            let axName = axTitle(pid: pid, wid: windowID)
            let cgName = (info[kCGWindowName as String] as? String) ?? ""
            let rawTitle = (axName?.isEmpty == false) ? axName! : cgName

            // 창의 중심이 어느 모니터에 있는지 판별
            guard let screen = screen(containing: CGPoint(x: frame.midX, y: frame.midY)) else { continue }
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }

            let ref = WindowRef(windowID: windowID, title: cleanTitle(rawTitle, bundleID: bundleID), pid: pid, frame: frame)

            perDisplay[displayID, default: [:]][bundleID, default: []].append(ref)

            if appMeta[bundleID] == nil {
                appMeta[bundleID] = (app.localizedName ?? bundleID, app.icon)
            }
        }

        // 2.3 최소화된 창 — 온스크린 목록엔 없어 위 루프가 못 잡음. 기본 독처럼 목록에 포함.
        //     AX로 최소화 여부를 확인한 창만 (다른 데스크탑·숨김·크롬 내부창 제외).
        for (pid, cands) in offscreenByPid {
            guard pid != myPID, let app = appCache[pid], app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier, bundleID != myBundleID else { continue }
            for m in fetchAXMinimized(pid: pid) {
                let hit = cands.first { $0.wid == m.wid }
                    ?? cands.first { !$0.name.isEmpty && (m.title == $0.name || m.title.hasPrefix($0.name + " - ")) }
                guard let c = hit,
                      let screen = screen(containing: CGPoint(x: c.frame.midX, y: c.frame.midY)),
                      let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                else { continue }
                if perDisplay[displayID]?[bundleID]?.contains(where: { $0.windowID == c.wid }) == true { continue }
                let base = cleanTitle(c.name.isEmpty ? m.title : c.name, bundleID: bundleID)
                let ref = WindowRef(windowID: c.wid, title: base + Lang.t(" (최소화)", " (minimized)"), pid: pid, frame: c.frame)
                perDisplay[displayID, default: [:]][bundleID, default: []].append(ref)
                if appMeta[bundleID] == nil { appMeta[bundleID] = (app.localizedName ?? bundleID, app.icon) }
            }
        }

        // 2.5 유휴/가림으로 온스크린 목록에서 빠진 창을 전체 목록으로 보정 → 탭 자리 유지.
        // 크롬/브레이브/PWA는 AX 창목록을 안 내주므로 AX 대신 전체 창 목록의 생존 여부로 판단(앱 무관).
        let now = Date()

        // 창ID가 전체 목록에 살아있고 지정 모니터에 있으면 최신 frame 반환
        func aliveFrame(_ wid: CGWindowID, on displayID: CGDirectDisplayID) -> CGRect? {
            guard let frame = fullFrames[wid], frame.width >= 60, frame.height >= 40,
                  let s = screen(containing: CGPoint(x: frame.midX, y: frame.midY)),
                  let d = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  d == displayID else { return nil }
            return frame
        }

        var presentKeys = Set<String>()
        var pidForKey: [String: pid_t] = [:]
        var widsForKey: [String: [CGWindowID]] = [:]
        for (displayID, bundleMap) in perDisplay {
            for (bundleID, windows) in bundleMap {
                let key = "\(displayID):\(bundleID)"
                presentKeys.insert(key)
                pidForKey[key] = windows.first?.pid

                // 창 단위 병합: 앱은 보이는데 형제 창 일부만 온스크린서 빠진 경우(크롬·브레이브 다중창)
                // 이전에 알던 창이 전체 목록에 살아있고 같은 모니터면 유지
                var merged = windows
                if let prev = placementCache[key] {
                    let cur = Set(windows.map { $0.windowID })
                    for ref in prev.windows where !cur.contains(ref.windowID) {
                        if let f = aliveFrame(ref.windowID, on: displayID) {
                            merged.append(WindowRef(windowID: ref.windowID, title: ref.title, pid: ref.pid, frame: f))
                        }
                    }
                }
                if merged.count != windows.count { perDisplay[displayID]?[bundleID] = merged }
                widsForKey[key] = merged.map { $0.windowID }

                let meta = appMeta[bundleID] ?? (bundleID, nil)
                placementCache[key] = Placement(name: meta.name, icon: meta.icon,
                                                windows: merged, lastConfirmed: now)
            }
        }

        // 전환 로그 — 새로 등장 / 온스크린에서 사라짐 (pid 변화로 앱 재시작 감지)
        func nameOf(_ key: String) -> String {
            let bid = key.split(separator: ":", maxSplits: 1).map(String.init).last ?? key
            return appMeta[bid]?.name ?? placementCache[key]?.name ?? bid
        }
        for key in presentKeys.subtracting(loggedPresent) {
            let pid = pidForKey[key] ?? 0
            let wids = widsForKey[key] ?? []
            if let old = lastPid[key], old != pid {
                Log.tracker("RELAUNCH  \(nameOf(key))  pid \(old)→\(pid)  wid=\(wids)  [\(key)]")
            } else {
                Log.tracker("APPEAR    \(nameOf(key))  pid=\(pid)  wid=\(wids)  [\(key)]")
            }
        }
        for key in loggedPresent.subtracting(presentKeys) {
            let bid = key.split(separator: ":", maxSplits: 1).map(String.init).last ?? key
            let inFull = (placementCache[key]?.windows ?? []).contains { fullFrames[$0.windowID] != nil }
            Log.tracker("OFFSCREEN \(nameOf(key))  (온스크린서 빠짐, 전체목록 잔존=\(inFull), 앱생존=\(appAlive(bid)))  [\(key)]")
        }
        // 창 단위 로그 — 계속 떠 있는 앱에서 창이 추가/빠진 경우 (APPEAR/OFFSCREEN은 앱 단위라 못 잡음)
        for key in presentKeys.intersection(loggedPresent) {
            let curSet = Set(widsForKey[key] ?? [])
            let before = loggedWids[key] ?? []
            for w in curSet.subtracting(before) {
                Log.tracker("WIN+      \(nameOf(key))  wid=\(w)  (창 \(curSet.count)개)  [\(key)]")
            }
            for w in before.subtracting(curSet) {
                Log.tracker("WIN-      \(nameOf(key))  wid=\(w)  (전체목록 잔존=\(fullFrames[w] != nil), 창 \(curSet.count)개)  [\(key)]")
            }
        }
        for key in presentKeys { loggedWids[key] = Set(widsForKey[key] ?? []) }
        for key in loggedPresent.subtracting(presentKeys) { loggedWids[key] = nil }

        for key in presentKeys { if let p = pidForKey[key] { lastPid[key] = p } }
        loggedPresent = presentKeys
        for key in Array(placementCache.keys) {
            if presentKeys.contains(key) { continue }
            guard var placement = placementCache[key] else { continue }
            let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let displayID = CGDirectDisplayID(parts[0]) else {
                placementCache[key] = nil; continue
            }
            let bundleID = parts[1]

            // 캐시된 창ID가 전체 목록에 아직 살아있고, 여전히 이 모니터에 있는가.
            // (창을 진짜 닫으면 그 windowID가 전체 목록에서 사라짐 → 탭 제거)
            let aliveRefs: [WindowRef] = placement.windows.compactMap { ref in
                guard let frame = fullFrames[ref.windowID],
                      frame.width >= 60, frame.height >= 40,
                      let s = screen(containing: CGPoint(x: frame.midX, y: frame.midY)),
                      let d = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                      d == displayID
                else { return nil }
                return WindowRef(windowID: ref.windowID, title: ref.title, pid: ref.pid, frame: frame)
            }

            if !aliveRefs.isEmpty {
                // 창 살아있음 → 자리 유지 (프레임 최신화)
                placement.windows = aliveRefs
                placement.lastConfirmed = now
                placementCache[key] = placement
                perDisplay[displayID, default: [:]][bundleID] = aliveRefs
                if appMeta[bundleID] == nil { appMeta[bundleID] = (placement.name, placement.icon) }
            } else if now.timeIntervalSince(placement.lastConfirmed) <= stickyGrace {
                // 일시적 누락 → 짧은 유예 동안 캐시된 자리 유지 (깜빡임 방지)
                perDisplay[displayID, default: [:]][bundleID] = placement.windows
                if appMeta[bundleID] == nil { appMeta[bundleID] = (placement.name, placement.icon) }
            } else {
                // 창이 진짜 닫힘(전체목록에서도 windowID 소멸) → 캐시 제거 = 탭 사라짐
                let held = now.timeIntervalSince(placement.lastConfirmed)
                Log.tracker("DROP      \(placement.name)  (창 소멸, 유예 \(String(format: "%.1f", held))s 경과 → 탭 제거, 앱생존=\(appAlive(bundleID)))  [\(key)]")
                placementCache[key] = nil
            }
        }

        // 3. 각 모니터별로 AppOnScreen 배열 만들고 최근 사용순 정렬 후 최대 N개 자름
        var result: [MonitorSnapshot] = []
        for screen in NSScreen.screens {
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            let bundleMap = perDisplay[displayID] ?? [:]

            var apps: [AppOnScreen] = []
            for (bundleID, windows) in bundleMap {
                let meta = appMeta[bundleID] ?? (bundleID, nil)
                let key = "\(displayID):\(bundleID)"
                let lastActivated = lastActivatedMap[key] ?? Date(timeIntervalSince1970: 0)
                apps.append(AppOnScreen(
                    bundleID: bundleID,
                    name: meta.name,
                    icon: meta.icon,
                    windows: windows,
                    lastActivated: lastActivated
                ))
            }

            // 최대치 초과 시 어느 앱을 잘라낼지만 최근 사용순으로 결정하고,
            // 표시될 최종 목록은 이름순으로 고정 → 클릭해도 자리 안 바뀜
            // 해상도별 최대치 다름 (1080 초과 = 12, 이하 = 10)
            let maxCount = Settings.shared.maxApps(for: screen)
            if apps.count > maxCount {
                apps.sort {
                    if $0.lastActivated != $1.lastActivated { return $0.lastActivated > $1.lastActivated }
                    return $0.name < $1.name
                }
                apps = Array(apps.prefix(maxCount))
            }
            apps.sort { $0.name < $1.name }

            result.append(MonitorSnapshot(displayID: displayID, apps: apps))
        }

        return result
    }

    // 한 앱(pid)의 최소화된 AX 창 — (windowID(못 얻으면 0), AX 제목)
    private func fetchAXMinimized(pid: pid_t) -> [(wid: CGWindowID, title: String)] {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.1)
        var wRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &wRef) == .success,
              let axWins = wRef as? [AXUIElement] else { return [] }
        var out: [(wid: CGWindowID, title: String)] = []
        for w in axWins {
            var mRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &mRef) == .success,
                  (mRef as? Bool) == true else { continue }
            var wid: CGWindowID = 0
            _ = _AXUIElementGetWindow(w, &wid)
            out.append((wid, AXWindowLookup.title(w)))
        }
        return out
    }

    // 한 앱(pid)의 AX 창들에서 windowID→제목 맵 구성.
    // _AXUIElementGetWindow로 AX창을 CGWindowID에 매칭 (WindowActivator에 선언된 심볼).
    private func fetchAXTitles(pid: pid_t) -> [CGWindowID: String] {
        var map: [CGWindowID: String] = [:]
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.1)
        var wRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &wRef) == .success,
              let axWins = wRef as? [AXUIElement] else { return map }
        for axWin in axWins {
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(axWin, &wid) == .success, wid != 0 else { continue }
            var tRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWin, kAXTitleAttribute as CFString, &tRef) == .success,
               let t = tRef as? String {
                map[wid] = t
            }
        }
        return map
    }

    // 해당 bundleID 앱이 아직 실행 중인지 (DROP/OFFSCREEN이 창만 버린 건지 앱 종료인지 구분용)
    private func appAlive(_ bundleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == bundleID && !$0.isTerminated
        }
    }

    // 특정 전역 좌표가 어느 NSScreen에 속하는지 (CGWindow는 좌상단 원점, NSScreen은 좌하단 원점)
    private func screen(containing pointTopLeft: CGPoint) -> NSScreen? {
        // CGWindow의 y는 primary top 기준으로 아래쪽 양수
        // NSScreen.frame은 primary bottom 기준으로 위쪽 양수
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let flipped = CGPoint(x: pointTopLeft.x, y: primaryHeight - pointTopLeft.y)
        return NSScreen.screens.first(where: { $0.frame.contains(flipped) })
    }

    // 앱별 창 제목 정리 — 브라우저 접미사 등 제거
    private func cleanTitle(_ raw: String, bundleID: String) -> String {
        var t = raw
        let suffixes = [
            " - Google Chrome",
            " - Brave",
            " - Microsoft Edge",
            " – Safari",
            " - Firefox"
        ]
        for s in suffixes {
            if t.hasSuffix(s) {
                t = String(t.dropLast(s.count))
                break
            }
        }
        if t.isEmpty { t = "(제목 없음)" }
        return t
    }
}
