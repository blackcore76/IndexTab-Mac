import Cocoa
import CoreText
import UniformTypeIdentifiers

// 번들 폰트 로더 — 시스템에 없는 Noto Sans Display Italic을 앱 실행 시 등록.
enum AppFonts {
    private static var registered = false

    static func registerBundledFonts() {
        guard !registered else { return }
        registered = true
        if let url = Bundle.main.url(forResource: "NotoSansDisplay-Italic", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    // 영문 세로 표기용 — Noto Sans Display 400 이탤릭. 없으면 시스템 이탤릭 폴백.
    static func rotatedLatin(_ size: CGFloat) -> NSFont {
        if let f = NSFont(name: "NotoSansDisplay-Italic", size: size) { return f }
        let base = NSFont.systemFont(ofSize: size, weight: .medium)
        return NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var tracker: WindowTracker!
    private var bars: [CGDirectDisplayID: IndexBar] = [:]
    private var activity: NSObjectProtocol?
    private var latestSnapshots: [MonitorSnapshot] = []   // 런처 창 목록용

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppFonts.registerBundledFonts()
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        Log.tracker("========== IndexTab v\(ver) 시작 (pid=\(ProcessInfo.processInfo.processIdentifier)) ==========")

        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "IndexTab must stay active"
        )
        ProcessInfo.processInfo.disableAutomaticTermination("IndexTab must stay active")
        ProcessInfo.processInfo.disableSuddenTermination()

        setupStatusBar()
        setupTracker()
        rebuildBars()
        // 일시정지 상태로 재시작된 경우 폴링도 멈춤 (바는 rebuildBars 가드로 이미 빈 상태)
        if Settings.shared.isPaused { tracker.stop() }
        // 모니터 경계 멈칫 (CursorLens에서 옮겨 옴)
        EdgeBump.shared.setActive(!Settings.shared.isPaused)
        EdgeBump.shared.start()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
    }

    // MARK: - 상태바

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "square.grid.3x1.below.line.grid.1x2",
                                   accessibilityDescription: "IndexTab")
        }
        statusItem.menu = buildMenu()
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    private func refreshMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        if !Accessibility.isTrusted {
            let warn = NSMenuItem(
                title: Lang.t("⚠️ 손쉬운 사용 권한 필요 — 클릭해서 복구",
                              "⚠️ Accessibility permission needed — click to fix"),
                action: #selector(fixAccessibility), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
            menu.addItem(NSMenuItem.separator())
        }

        // 설정 창 열기 (모니터별 설정·고정 앱·일반은 별도 창으로)
        let settingsItem = NSMenuItem(title: Lang.t("설정...", "Settings..."), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        // 일시정지 토글 — 게임 등 엣지를 쓰는 프로그램과 겹칠 때 사이드 탭 전면 정지
        let pauseItem = NSMenuItem(title: Lang.t("IndexTab 일시정지", "Pause IndexTab"),
                                   action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        pauseItem.state = Settings.shared.isPaused ? .on : .off
        menu.addItem(pauseItem)

        let restartItem = NSMenuItem(title: Lang.t("IndexTab 재시작", "Restart IndexTab"), action: #selector(restartApp), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        let quitItem = NSMenuItem(title: Lang.t("IndexTab 종료", "Quit IndexTab"), action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private var settingsWC: SettingsWindowController?

    @objc private func openSettings() {
        if settingsWC == nil {
            let wc = SettingsWindowController()
            wc.onSettingsChanged = { [weak self] in
                self?.rebuildBars()
                self?.tracker.refreshNow()
            }
            wc.onOpenLog = { [weak self] in self?.openLog() }
            settingsWC = wc
        }
        settingsWC?.present()
    }

    // MARK: - 런처 (이 모니터로 불러오기) + 고정 앱

    // 끌어올 대상 — 특정 창(windowID>0) 또는 앱 단위(windowID=0, 꺼진 고정앱 실행용)
    final class PullTarget {
        let displayID: CGDirectDisplayID
        let bundleID: String
        let pid: pid_t
        let windowID: CGWindowID   // 0 = 앱 단위(실행/활성)
        init(displayID: CGDirectDisplayID, bundleID: String, pid: pid_t, windowID: CGWindowID) {
            self.displayID = displayID; self.bundleID = bundleID; self.pid = pid; self.windowID = windowID
        }
    }

    // displayID → 모니터 번호(1,2,3…) — NSScreen.screens 순서(메뉴 순서와 동일)
    private func monitorNumber(for displayID: CGDirectDisplayID) -> Int {
        Settings.shared.monitorNumber(for: displayID)
    }

    // 창 제목 30자 절삭
    private func trimTitle(_ s: String, max: Int = 30) -> String {
        s.count <= max ? s : String(s.prefix(max)) + "…"
    }

    // 제목 앞의 "[...]" 태그 구간만 고정폭(SF Mono) → [M1]/[M2]/[--] 폭 통일.
    // 나머지는 메뉴 기본 폰트. 메뉴 아이템에 attributedTitle로 적용.
    private func launcherAttributedTitle(_ title: String) -> NSAttributedString {
        let full = NSMutableAttributedString(string: title)
        let menuFont = NSFont.menuFont(ofSize: 0)
        full.addAttribute(.font, value: menuFont, range: NSRange(location: 0, length: (title as NSString).length))
        // 맨 앞 "[...]" 구간을 모노폰트로
        if title.hasPrefix("["), let close = title.firstIndex(of: "]") {
            let tagLen = title.distance(from: title.startIndex, to: close) + 1
            let mono = NSFont.monospacedSystemFont(ofSize: menuFont.pointSize, weight: .regular)
            full.addAttribute(.font, value: mono, range: NSRange(location: 0, length: tagLen))
        }
        return full
    }

    // 런처 목록: 전체 열린 창(창별, [M#] 표시) + 고정했지만 창 없는 앱(앱 단위).
    // 정렬은 [M#] 접두어를 무시하고 앱이름·창제목 기준 → 같은 앱이 한데 모임.
    private func launcherEntries(forDisplay displayID: CGDirectDisplayID) -> [(title: String, target: PullTarget, icon: NSImage?)] {
        var byApp: [String: (name: String, icon: NSImage?, windows: [(win: WindowRef, mon: Int)])] = [:]
        var order: [String] = []
        for snap in latestSnapshots {
            let mon = monitorNumber(for: snap.displayID)
            for app in snap.apps {
                if byApp[app.bundleID] == nil {
                    byApp[app.bundleID] = (app.name, app.icon, [])
                    order.append(app.bundleID)
                }
                for w in app.windows { byApp[app.bundleID]?.windows.append((w, mon)) }
            }
        }

        // (표시제목, 정렬키, 대상, 아이콘)
        var rows: [(title: String, sortKey: String, target: PullTarget, icon: NSImage?)] = []
        for bundleID in order {
            guard let info = byApp[bundleID] else { continue }
            var seenWID = Set<CGWindowID>()
            let wins = info.windows.filter { seenWID.insert($0.win.windowID).inserted }
            if wins.count <= 1, let e = wins.first {
                rows.append(("[M\(e.mon)] \(info.name)", info.name,
                             PullTarget(displayID: displayID, bundleID: bundleID, pid: e.win.pid, windowID: e.win.windowID),
                             info.icon))
            } else {
                for e in wins.sorted(by: { $0.win.windowID < $1.win.windowID }) {
                    let t = trimTitle(e.win.title)
                    rows.append(("[M\(e.mon)] \(info.name) · \(t)", "\(info.name) \(t)",
                                 PullTarget(displayID: displayID, bundleID: bundleID, pid: e.win.pid, windowID: e.win.windowID),
                                 info.icon))
                }
            }
        }
        // 창 없는 고정 앱(꺼짐) — 어느 모니터에도 없음 → [--] 표시(클릭 시 이 모니터로 실행)
        var seenPin = Set<String>()
        let pins = (Settings.shared.allFixedBundleIDs + Settings.shared.pinnedAppList).filter { seenPin.insert($0).inserted }
        for id in pins where byApp[id] == nil {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                rows.append(("[--] \(name)", name,
                             PullTarget(displayID: displayID, bundleID: id, pid: 0, windowID: 0),
                             NSWorkspace.shared.icon(forFile: url.path)))
            }
        }
        // 앱이름(+창제목) 기준 정렬 — [M#] 접두어는 무시
        rows.sort { $0.sortKey.localizedCaseInsensitiveCompare($1.sortKey) == .orderedAscending }
        return rows.map { ($0.title, $0.target, $0.icon) }
    }

    private func screen(forDisplayID id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }
    }

    @objc private func pullApp(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? PullTarget,
              let screen = screen(forDisplayID: t.displayID) else { return }
        if t.windowID != 0 {
            WindowMover.move(pid: t.pid, windowID: t.windowID, to: screen)   // 특정 창을 이 모니터로
        } else {
            WindowMover.activate(bundleId: t.bundleID, screen: screen)       // 앱 단위(실행/활성)
        }
    }

    @objc private func fixAccessibility() {
        Accessibility.showLostPermissionAlert()
    }

    // 일시정지 토글 — 켜면 트래커 정지 + 모든 사이드 탭/런처 내림, 끄면 원상복구
    @objc private func togglePause() {
        Settings.shared.isPaused.toggle()
        if Settings.shared.isPaused {
            tracker.stop()
            rebuildBars()          // paused 가드로 전부 내려가고 빈 상태 유지
        } else {
            tracker.start()        // 폴링 재개 (start가 즉시 1회 갱신)
            rebuildBars()          // 바 다시 생성 → 갱신 시 채워짐
        }
    }

    @objc private func restartApp() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; open \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    // 진단 로그 파일을 기본 텍스트 편집기로 연다 (없으면 빈 파일 생성 후)
    @objc private func openLog() {
        if !FileManager.default.fileExists(atPath: Log.fileURL.path) {
            try? "".data(using: .utf8)?.write(to: Log.fileURL)
        }
        NSWorkspace.shared.open(Log.fileURL)
    }

    // MARK: - 트래커 · 사이드바 관리

    private func setupTracker() {
        tracker = WindowTracker()
        tracker.onUpdate = { [weak self] snapshots in
            self?.latestSnapshots = snapshots
            self?.apply(snapshots: snapshots)
        }
        tracker.start()
    }

    @objc private func rebuildBars() {
        // 화면 파라미터가 바뀌었을 수 있으니 기존 바 다 정리하고 다시 만듦
        for (_, bar) in bars {
            bar.orderOut(nil)
        }
        bars.removeAll()

        // 일시정지 상태면 사이드 탭을 만들지 않고 빈 상태 유지
        guard !Settings.shared.isPaused else { updateEdgeZones(); return }

        for screen in NSScreen.screens {
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            guard Settings.shared.isEnabled(for: displayID) else { continue }
            let bar = IndexBar(displayID: displayID, screen: screen, tracker: tracker)
            bar.onLauncherMenu = { [weak self] did in self?.buildLauncherMenu(for: did) ?? NSMenu() }
            bars[displayID] = bar
        }
        updateEdgeZones()
    }

    // 탭 바 위치(가장자리·높이)를 경계 멈칫에 알려줌 — NS 좌표(아래가 0) → CG 좌표(위가 0)
    func updateEdgeZones() {
        let h = NSScreen.screens.first?.frame.height ?? 0
        let zones = bars.map { (id, bar) -> EdgeBump.Zone in
            let f = bar.frame
            return EdgeBump.Zone(display: id, onLeft: bar.isOnLeft, y0: h - f.maxY, y1: h - f.minY)
        }
        EdgeBump.shared.setZones(zones)
        EdgeBump.shared.setActive(!Settings.shared.isPaused)
    }

    // 바 끝 런처 탭이 띄울 메뉴 (창 단위 목록, pullApp 동작 공유)
    func buildLauncherMenu(for displayID: CGDirectDisplayID) -> NSMenu {
        let menu = NSMenu()
        for e in launcherEntries(forDisplay: displayID) {
            let it = NSMenuItem(title: e.title, action: #selector(pullApp(_:)), keyEquivalent: "")
            it.attributedTitle = launcherAttributedTitle(e.title)
            it.target = self
            it.representedObject = e.target
            if let icon = e.icon { icon.size = NSSize(width: 16, height: 16); it.image = icon }
            menu.addItem(it)
        }
        if menu.items.isEmpty {
            let empty = NSMenuItem(title: Lang.t("불러올 앱 없음", "No apps to bring"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        return menu
    }

    private func apply(snapshots: [MonitorSnapshot]) {
        for snap in snapshots {
            guard let bar = bars[snap.displayID] else { continue }
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == snap.displayID
            }) else { continue }
            let fixed = fixedApps(for: snap.displayID, in: snap, all: snapshots)
            let fixedIDs = Set(fixed.map { $0.bundleID })
            let dynamic = snap.apps.filter { !fixedIDs.contains($0.bundleID) }
            bar.update(apps: fixed + dynamic, fixedCount: fixed.count, screen: screen)
        }
        updateEdgeZones()
    }

    // 이 모니터의 고정 탭 — 사용자 순서대로. 이 모니터 창이 있으면 그대로, 없으면 꺼짐/다른 모니터 상태로 구성.
    private func fixedApps(for displayID: CGDirectDisplayID, in snap: MonitorSnapshot, all: [MonitorSnapshot]) -> [AppOnScreen] {
        var out: [AppOnScreen] = []
        for id in Settings.shared.fixedTabs(for: displayID) {
            var elsewhere: [(win: WindowRef, mon: Int)] = []
            for other in all where other.displayID != displayID {
                let mon = monitorNumber(for: other.displayID)
                for a in other.apps where a.bundleID == id {
                    elsewhere += a.windows.map { ($0, mon) }
                }
            }
            if var a = snap.apps.first(where: { $0.bundleID == id }) {
                a.fixed = true
                a.elsewhere = elsewhere
                out.append(a)
                continue
            }
            let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { !$0.isTerminated }
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            guard runningApp != nil || url != nil else { continue }   // 삭제된 앱은 건너뜀
            let name = runningApp?.localizedName
                ?? url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                ?? id
            let icon = runningApp?.icon ?? url.map { NSWorkspace.shared.icon(forFile: $0.path) }
            out.append(AppOnScreen(bundleID: id, name: name, icon: icon, windows: [],
                                   lastActivated: .distantPast, fixed: true,
                                   running: runningApp != nil, elsewhere: elsewhere))
        }
        return out
    }

    @objc private func screensChanged() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(rebuildBars), object: nil)
        perform(#selector(rebuildBars), with: nil, afterDelay: 0.5)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenu(menu)
    }
}
