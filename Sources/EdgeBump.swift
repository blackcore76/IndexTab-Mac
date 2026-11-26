import Cocoa

// MARK: - 모니터 경계 멈칫 (Edge-hold, 코드명 EdgeBump) — CursorLens에서 옮겨 옴
// 커서가 옆 모니터로 넘어가려 하면 지금 모니터 가장자리에 잠깐(기본 0.2초) 붙잡아 두고,
// 그 뒤에도 계속 밀면 넘어감. 멈칫 후 1.5초 안에 다시 밀면 바로 통과.
// IndexTab용: 기본은 "탭 바가 있는 쪽 가장자리 + 탭 높이"에서만 멈칫 → 이음새에 붙은 탭을 쉽게 맞힘.
// 마우스 이동만 별도 스레드 이벤트 탭에서 처리(메인 스레드가 바빠도 커서가 안 버벅임). 손쉬운 사용 권한 필요.

final class EdgeBump {
    static let shared = EdgeBump()
    static let holdOptions: [Double] = [0, 0.1, 0.2, 0.3, 0.5]

    /// 탭 바가 차지한 가장자리 구간 (CG 전역 좌표, 위가 0)
    struct Zone { let display: CGDirectDisplayID; let onLeft: Bool; let y0: CGFloat; let y1: CGFloat }

    private let lock = NSLock()
    private var _zones: [Zone] = []
    private var _active = true          // 일시정지면 false
    private var tap: CFMachPort?
    private var home: CGDirectDisplayID = 0
    private var holdStart: CFTimeInterval = 0
    private(set) var running = false

    func setZones(_ z: [Zone]) { lock.lock(); _zones = z; lock.unlock() }
    func setActive(_ v: Bool) { lock.lock(); _active = v; lock.unlock() }
    private func snapshot() -> ([Zone], Bool) { lock.lock(); defer { lock.unlock() }; return (_zones, _active) }

    func start() {
        guard !running else { return }
        running = true
        let th = Thread { [weak self] in
            guard let self else { return }
            let mask: CGEventMask = 1 << CGEventType.mouseMoved.rawValue
            guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                            options: .defaultTap, eventsOfInterest: mask,
                                            callback: edgeBumpCallback,
                                            userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
                Log.tracker("EDGEHOLD 이벤트 탭 생성 실패 (손쉬운 사용 권한 확인)")
                self.running = false
                return
            }
            self.tap = t
            let src = CFMachPortCreateRunLoopSource(nil, t, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
            CFRunLoopRun()
        }
        th.name = "IndexTab.EdgeBump"
        th.qualityOfService = .userInteractive
        th.start()
    }

    private func display(at p: CGPoint) -> CGDirectDisplayID {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(p, 1, &id, &count)
        return count > 0 ? id : 0
    }

    /// 점 p와 사각형 b 사이 거리 (안쪽이면 0)
    private func distance(_ p: CGPoint, _ b: CGRect) -> CGFloat {
        let dx = max(b.minX - p.x, 0, p.x - b.maxX)
        let dy = max(b.minY - p.y, 0, p.y - b.maxY)
        return max(dx, dy)
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        }
        let hold = Settings.shared.edgeHold
        let (zones, active) = snapshot()
        let p = event.location
        let d = display(at: p)
        guard active, hold > 0, d != 0 else { home = d; holdStart = 0; return pass }
        if home == 0 || d == home { home = d; return pass }

        let hb = CGDisplayBounds(home)
        // 경계 근처에서 넘어간 게 아니면(다른 앱이 커서를 옮긴 경우 등) 그냥 통과
        if hb.isEmpty || distance(p, hb) > 120 { home = d; holdStart = 0; return pass }

        let q = CGPoint(x: min(max(p.x, hb.minX), hb.maxX - 1),
                        y: min(max(p.y, hb.minY), hb.maxY - 1))
        if Settings.shared.edgeHoldTabsOnly {
            // 왼쪽/오른쪽 이음새 중 탭 바가 붙은 쪽, 탭 높이(위아래 30pt 여유)에서만
            let side: Bool? = p.x < hb.minX ? true : (p.x >= hb.maxX ? false : nil)
            let hit = side != nil && zones.contains {
                $0.display == home && $0.onLeft == side! && q.y >= $0.y0 - 30 && q.y <= $0.y1 + 30
            }
            if !hit { home = d; holdStart = 0; return pass }
        }

        let now = CACurrentMediaTime()
        if holdStart > 0 {
            let el = now - holdStart
            if el >= hold && el < hold + 1.5 {   // 충분히 멈칫했고 계속 미는 중 → 넘어가기
                home = d
                holdStart = 0
                return pass
            }
            if el >= hold + 1.5 { holdStart = now }   // 오래 전 멈칫은 무효 → 새로 멈칫
        } else {
            holdStart = now
        }
        // 지금 모니터 가장자리에 붙잡아 두기
        event.location = q
        CGWarpMouseCursorPosition(q)
        CGAssociateMouseAndMouseCursorPosition(1)   // 워프 뒤 커서가 잠깐 굳는 것 방지
        return pass
    }
}

let edgeBumpCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<EdgeBump>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
}
