import Cocoa
import ApplicationServices

// SubDock에서 이식 — 앱의 창을 지정한 모니터로 "끌어오기"(이동 후 앞으로).
// 런처에서 선택한 앱을 이 모니터로 불러올 때 사용.
// (기존 탭 클릭의 제자리 raise는 WindowActivator가 담당 — 역할 분리)
enum WindowMover {

    // 특정 창(windowID) 하나를 지정 화면으로 이동 후 앞으로. 런처에서 창 골라 가져올 때.
    static func move(pid: pid_t, windowID: CGWindowID, to screen: NSScreen) {
        guard Accessibility.isTrusted else {
            Accessibility.showLostPermissionAlert()
            return
        }
        guard let window = AXWindowLookup.find(pid: pid, windowID: windowID) else { return }

        if isMinimized(window) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        // 이미 목표 화면이면 위치 보존, 앞으로만
        if !isOnScreen(window, screen: screen) {
            let visibleFrame = screen.visibleFrame
            let primaryHeight = NSScreen.screens[0].frame.height
            let winSize = currentSize(of: window)
            let topInAX = primaryHeight - visibleFrame.maxY
            var position = CGPoint(
                x: visibleFrame.origin.x + max(0, (visibleFrame.width  - winSize.width)  / 2),
                y: topInAX             + max(0, (visibleFrame.height - winSize.height) / 2)
            )
            if let pos = AXValueCreate(.cgPoint, &position) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos)
            }
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private static func axWindowID(_ axWindow: AXUIElement) -> CGWindowID {
        var wid: CGWindowID = 0
        _ = _AXUIElementGetWindow(axWindow, &wid)
        return wid
    }

    // 번들ID 기반 — 실행 중이면 지정 화면으로 옮겨 앞으로, 꺼져 있으면 실행 후 이동
    static func activate(bundleId: String, screen: NSScreen) {
        guard !bundleId.isEmpty else { return }

        // Finder는 서드파티에 창 목록을 안 내주는 특수 시스템 앱 — 이동 불가, 앞으로만
        if bundleId == "com.apple.finder" {
            if let finder = NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == bundleId }) {
                finder.unhide()
                finder.activate(options: [.activateIgnoringOtherApps])
            } else {
                openBundle(bundleId)
            }
            return
        }

        guard Accessibility.isTrusted else {
            Accessibility.showLostPermissionAlert()
            return
        }

        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId }) {
            running.unhide()
            // 살아있지만 창이 없는 앱(X로 닫은 것)은 reopen으로 창을 만들어줌
            if !appHasWindow(running.processIdentifier) {
                openBundle(bundleId)
            }
        } else {
            openBundle(bundleId)
        }

        scheduleMove(bundleId: bundleId, screen: screen, attemptsLeft: 10)
    }

    private static func openBundle(_ bundleId: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-b", bundleId]
        try? task.run()
    }

    private static func appHasWindow(_ pid: pid_t) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { return false }
        return wins.contains { isStandardWindow($0) }
    }

    private static func scheduleMove(bundleId: String, screen: NSScreen, attemptsLeft: Int) {
        var moved = false
        if let app = NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == bundleId }) {
            moved = performMove(pid: app.processIdentifier, screen: screen)
            if moved {
                app.activate(options: [.activateIgnoringOtherApps])
                return
            }
        }
        if attemptsLeft > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                scheduleMove(bundleId: bundleId, screen: screen, attemptsLeft: attemptsLeft - 1)
            }
        }
    }

    @discardableResult
    private static func performMove(pid: pid_t, screen: NSScreen) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else { return false }

        let standard = windows.filter { isStandardWindow($0) }
        let candidates = standard.isEmpty ? windows : standard

        // 이미 목표 화면에 창이 있으면 그 창을 앞으로만 (위치/레이아웃 보존)
        if let onTarget = candidates.first(where: { !isMinimized($0) && isOnScreen($0, screen: screen) }) {
            AXUIElementPerformAction(onTarget, kAXRaiseAction as CFString)
            return true
        }

        // 없을 때만 메인 창을 끌어와 목표 화면 중앙 배치
        let window = mainWindow(of: axApp, among: candidates) ?? candidates[0]

        if isMinimized(window) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let visibleFrame = screen.visibleFrame
        let primaryHeight = NSScreen.screens[0].frame.height
        let winSize = currentSize(of: window)

        let topInAX = primaryHeight - visibleFrame.maxY
        var position = CGPoint(
            x: visibleFrame.origin.x + max(0, (visibleFrame.width  - winSize.width)  / 2),
            y: topInAX             + max(0, (visibleFrame.height - winSize.height) / 2)
        )

        if let pos = AXValueCreate(.cgPoint, &position) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos)
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)

        return isOnScreen(window, screen: screen)
    }

    // MARK: - Helpers

    private static func mainWindow(of axApp: AXUIElement, among candidates: [AXUIElement]) -> AXUIElement? {
        for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &ref) == .success,
               let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() {
                let win = value as! AXUIElement
                if candidates.contains(where: { CFEqual($0, win) }) { return win }
            }
        }
        return nil
    }

    private static func isStandardWindow(_ window: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &ref) == .success,
              let subrole = ref as? String else { return true }
        return subrole == (kAXStandardWindowSubrole as String)
    }

    private static func isMinimized(_ window: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &ref) == .success,
              let value = ref as? Bool else { return false }
        return value
    }

    private static func isOnScreen(_ window: AXUIElement, screen: NSScreen) -> Bool {
        let pos = currentPosition(of: window)
        let size = currentSize(of: window)
        let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)

        let primaryHeight = NSScreen.screens[0].frame.height
        let f = screen.frame
        let top = primaryHeight - f.maxY
        let bottom = primaryHeight - f.minY
        return center.x >= f.minX && center.x <= f.maxX
            && center.y >= top    && center.y <= bottom
    }

    private static func currentPosition(of window: AXUIElement) -> CGPoint {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &ref) == .success,
              let value = ref else { return .zero }
        var point = CGPoint.zero
        AXValueGetValue(value as! AXValue, .cgPoint, &point)
        return point
    }

    private static func currentSize(of window: AXUIElement) -> CGSize {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &ref) == .success,
              let value = ref else { return .zero }
        var size = CGSize.zero
        AXValueGetValue(value as! AXValue, .cgSize, &size)
        return size
    }
}
