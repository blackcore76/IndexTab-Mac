import Cocoa

// 한 모니터에 붙는 세로 인덱스 탭 스택 (창)
//
// 상호작용 모델:
//   평소 창 폭 28px, 탭들이 엣지에 세로로 쌓임. 탭 호버 시 창을 105px로 넓히고
//   그 탭만 제자리에서 28→105로 확장(아이콘+이름). 나머지 탭은 엣지 그대로.
//   하나의 창 = 연속 마우스 추적 → 유기적. 창 벗어나면 28px로 축소.
//
//   v0.1.8: WindowTracker 1.5초 주기 갱신이 호버를 깨지 않도록, 앱 목록(순서·구성)이
//   바뀌지 않았으면 탭을 재생성하지 않고 데이터만 갱신. 확장/축소 콘텐츠는 미리
//   만들어두고 표시 전환만 → 호버 시 재렌더 지연 제거.
class IndexBar: NSWindow {

    let displayID: CGDirectDisplayID
    private var apps: [AppOnScreen] = []
    private var appSignature: [String] = []   // 재생성 필요 판단용 (bundleID 순서)
    private var onLeft: Bool
    var isOnLeft: Bool { onLeft }   // 경계 멈칫 구간 계산용
    private weak var tracker: WindowTracker?

    // 기준 치수 (배율 1.0). 실제 치수는 recomputeMetrics에서 배율 적용.
    private let baseCollapsedW: CGFloat = 28
    private let baseExpandedW: CGFloat = 105
    private let baseTabHeight: CGFloat = 105
    private let baseOverlap: CGFloat = 8

    private var scale: CGFloat = 1
    private var collapsedW: CGFloat = 28
    private var expandedW: CGFloat = 105
    private var tabHeight: CGFloat = 105
    private var tabOverlap: CGFloat = 8
    private var launcherIdleH: CGFloat = 28     // 대기 시 런처 높이(작게)
    private var launcherHoverH: CGFloat = 105    // 호버 시 세로로 뽑혀나온 높이

    private var tabs: [TabView] = []            // 앱 탭들 (런처는 별도 뷰)
    private var launcher: LauncherHandle!        // 맨 아래 독립 런처 핸들
    private var hoveredIndex: Int?
    private var fixedCount = 0                  // 맨 위 고정 탭 개수 (그 아래는 실행 중인 나머지)
    private var sepGap: CGFloat = 0             // 고정 탭과 나머지 사이 간격
    private var container: BarContainerView!

    // 투명 호버 모드 — 평소 숨김, 엣지 트리거에 마우스 닿으면 나타남
    private let transparentHover: Bool
    private var trigger: EdgeTriggerWindow?
    private var revealed = false

    // 이음새(옆 모니터가 맞닿은 엣지) 예민함 완화: 호버 인텐트 + 끈끈한 닫힘
    private var isSeamEdge = false            // 이 바의 엣지에 옆 모니터가 붙어있나
    private var revealTimer: Timer?           // reveal 지연(머물러야 나타남)
    private var hideTimer: Timer?             // dismiss 유예(잠깐 벗어나도 유지)
    private let revealDelay: TimeInterval = 0.13
    private let dismissGrace: TimeInterval = 1.0
    private var exitWatchdog: Timer?          // mouseExited 누락 대비 — 실제 커서 위치 주기 확인

    // 런처 메뉴 공급 (AppDelegate가 주입) — 이 모니터용 창 목록 메뉴 반환
    var onLauncherMenu: ((CGDirectDisplayID) -> NSMenu)?

    init(displayID: CGDirectDisplayID, screen: NSScreen, tracker: WindowTracker) {
        self.displayID = displayID
        self.tracker = tracker
        self.onLeft = Settings.shared.onLeft(for: displayID)
        self.transparentHover = Settings.shared.transparentHover(for: displayID)

        super.init(contentRect: NSRect(x: 0, y: 0, width: 28, height: 400),
                   styleMask: .borderless, backing: .buffered, defer: false)

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true

        let cv = BarContainerView(frame: NSRect(x: 0, y: 0, width: 28, height: 400))
        cv.wantsLayer = true
        cv.onExitBar = { [weak self] in self?.hoverExitAll() }
        cv.onMouseMoved = { [weak self] p in self?.routeHover(at: p) }
        container = cv
        contentView = cv

        recomputeMetrics(screen: screen)

        // 독립 런처 핸들 생성 (한 번만) — 위치는 layoutLauncher가 잡음
        let lh = LauncherHandle(onLeft: onLeft, scale: scale,
                                width: collapsedW, idleH: launcherIdleH, hoverH: launcherHoverH)
        lh.layer?.zPosition = 50   // 확장 시 앱 탭 위로
        lh.onClick = { [weak self, weak lh] event in
            guard let self = self, let lh = lh,
                  let menu = self.onLauncherMenu?(self.displayID) else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: lh)
        }
        launcher = lh
        cv.addSubview(lh)

        reposition(to: screen)
        orderFrontRegardless()

        // mouseExited 누락(빠른 이탈·모니터 경계 넘김) 대비: 실제 커서 위치를 주기 확인해 정리
        exitWatchdog = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.watchdogTick()
        }

        // 투명 호버 모드: 엣지 트리거 창을 만들고 바는 숨긴 채 시작
        if transparentHover {
            let t = EdgeTriggerWindow(onLeft: onLeft, screen: screen)
            t.onEnter = { [weak self] in self?.triggerEntered() }
            t.onExit = { [weak self] in self?.triggerExited() }
            trigger = t
            alphaValue = 0
            ignoresMouseEvents = true
            revealed = false
        }
    }

    // 트리거 스트립 진입 — 이음새면 잠깐 머물러야(호버 인텐트) reveal, 바깥 엣지면 즉시
    private func triggerEntered() {
        hideTimer?.invalidate(); hideTimer = nil   // 닫힘 예약 취소(돌아옴)
        guard !revealed else { return }
        if isSeamEdge {
            guard revealTimer == nil else { return }
            revealTimer = Timer.scheduledTimer(withTimeInterval: revealDelay, repeats: false) { [weak self] _ in
                self?.revealTimer = nil
                self?.revealBar()
            }
        } else {
            revealBar()
        }
    }

    // 트리거 스트립에서 나감 — 아직 안 떴으면 reveal 예약 취소(그냥 지나간 것)
    private func triggerExited() {
        revealTimer?.invalidate(); revealTimer = nil
    }

    // 바를 페이드 인
    private func revealBar() {
        revealTimer?.invalidate(); revealTimer = nil
        hideTimer?.invalidate(); hideTimer = nil
        guard transparentHover, !revealed else { return }
        revealed = true
        ignoresMouseEvents = false
        orderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            animator().alphaValue = 1
        }
    }

    // 바에서 벗어남 — 이음새면 유예 후 닫힘(끈끈), 바깥 엣지면 즉시
    private func scheduleHide() {
        guard revealed else { return }
        if isSeamEdge {
            hideTimer?.invalidate()
            hideTimer = Timer.scheduledTimer(withTimeInterval: dismissGrace, repeats: false) { [weak self] _ in
                self?.hideTimer = nil
                self?.hideBar()
            }
        } else {
            hideBar()
        }
    }

    // 감시 틱 — 바가 "쓰이는 중"인데 커서가 실제로는 바 밖이면(exit 이벤트 누락) 정리
    private func watchdogTick() {
        let engaged = (hoveredIndex != nil) || (launcher?.isExpanded == true) || revealed
        guard engaged else { return }
        let inside = frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
        if inside {
            // 돌아옴 → 예약된 닫힘 취소
            if hideTimer != nil { hideTimer?.invalidate(); hideTimer = nil }
        } else if hideTimer == nil && revealTimer == nil {
            // 밖인데 아직 정리 안 됨 → exit 처리 (확장 접기 + (투명이면) 숨김 예약)
            hoverExitAll()
        }
    }

    // 실제로 바를 페이드 아웃 후 다시 트리거만 활성
    private func hideBar() {
        guard transparentHover, revealed else { return }
        revealed = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, !self.revealed else { return }   // 그새 다시 진입했으면 유지
            self.ignoresMouseEvents = true
            self.trigger?.orderFront(nil)     // 숨은 뒤 트리거가 이벤트 받도록
        })
    }

    // 모니터 배율에 맞춰 실제 치수 계산. 탭이 화면 세로를 넘치면 높이를 클램프.
    private func recomputeMetrics(screen: NSScreen) {
        scale = Settings.shared.tabScale(for: displayID, screen: screen)
        collapsedW = (baseCollapsedW * scale).rounded()
        expandedW = (baseExpandedW * scale).rounded()
        tabOverlap = (baseOverlap * scale).rounded()

        // 화면 넘침 방지: 런처는 마지막 탭에 flush(겹침 없음)로 붙으므로
        // 창 전체높이 = (n+1)*th - (n-1)*overlap  (앱 n개 겹침 + 런처 뽑힘 1탭분, 런처는 안 겹침).
        //   (n+1)*th - (n-1)*ov <= avail  →  th <= (avail + (n-1)*ov)/(n+1)
        let n = CGFloat(apps.count)
        var th = (baseTabHeight * scale).rounded()
        sepGap = (fixedCount > 0 && apps.count > fixedCount) ? ((baseOverlap + 12) * scale).rounded() : 0   // 겹침 상쇄분 + 실제 보이는 간격 12
        // 메뉴바·Dock 제외한 사용영역 기준 + 여유 24 (고정/나머지 간격 제외)
        let avail = screen.visibleFrame.height - 24 - sepGap
        let maxTh = (avail + max(0, n - 1) * tabOverlap) / (n + 1)
        if th > maxTh { th = max(50, maxTh.rounded()) }
        tabHeight = th

        launcherIdleH = min((28 * scale).rounded(), tabHeight)
        // 아이콘(18)+간격(5)+"불러오기"(4자×15)+상하패드 ≈ 102 필요 → 마지막 글자 안 잘리게
        launcherHoverH = min(tabHeight, (102 * scale).rounded())
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(apps: [AppOnScreen], fixedCount: Int, screen: NSScreen) {
        self.onLeft = Settings.shared.onLeft(for: displayID)
        // 구성 서명: 순서·고정 여부·실행 여부가 바뀌면 탭 재생성 (꺼짐↔켜짐 흐림 표시 반영)
        let newSig = apps.map { "\($0.bundleID)|\($0.fixed ? 1 : 0)|\($0.running ? 1 : 0)" }

        if newSig == appSignature && tabs.count == apps.count {
            // 구성 동일 → 재생성 안 함(호버 유지). 앱 탭 데이터만 갱신.
            self.apps = apps
            for i in apps.indices { tabs[i].updateApp(apps[i]) }
            // 호버 중이 아닐 때만 위치 재조정 (호버 중 리사이즈 방지)
            if hoveredIndex == nil { reposition(to: screen) }
            return
        }

        self.apps = apps
        self.appSignature = newSig
        self.fixedCount = fixedCount
        recomputeMetrics(screen: screen)
        rebuildTabs()
        reposition(to: screen)
    }

    // 앱 탭 영역 높이 (런처 제외)
    private func appTabsHeight() -> CGFloat {
        let n = apps.count
        return n == 0 ? 0 : CGFloat(n) * tabHeight - CGFloat(n - 1) * tabOverlap + sepGap
    }

    // 런처 상단 y — 설정 개념 버튼이라 탭 스택에 겹치지 않고 마지막 탭 바로 아래에 flush로 붙음.
    private func launcherTopY() -> CGFloat {
        apps.count == 0 ? 0 : appTabsHeight()
    }

    // 창 전체 높이 = 런처 상단 + 아래로 뽑힐 공간(hoverH). 아래 여유공간은 투명.
    private func totalHeight() -> CGFloat {
        launcherTopY() + launcherHoverH
    }

    // 이 바가 놓인 엣지에 옆 모니터가 맞닿아 있는지(이음새) 판별
    private func computeSeam(screen: NSScreen) {
        let f = screen.frame
        let edgeX = onLeft ? f.minX : f.maxX
        isSeamEdge = NSScreen.screens.contains { other in
            guard let od = other.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  od != displayID else { return false }
            let o = other.frame
            let yOverlap = min(f.maxY, o.maxY) - max(f.minY, o.minY)
            guard yOverlap > 10 else { return false }          // 세로로 겹쳐야 실제 이웃
            return onLeft ? abs(o.maxX - edgeX) < 2             // 왼쪽에 옆 모니터
                          : abs(o.minX - edgeX) < 2            // 오른쪽에 옆 모니터
        }
    }

    func reposition(to screen: NSScreen) {
        computeSeam(screen: screen)
        let w = (hoveredIndex == nil) ? collapsedW : expandedW
        let totalH = totalHeight()
        // 좌우는 물리 엣지, 상하는 사용영역(메뉴바·Dock 제외) 안에서 중앙 정렬
        let x: CGFloat = onLeft ? screen.frame.minX : screen.frame.maxX - w
        let vf = screen.visibleFrame
        var y = vf.origin.y + (vf.height - totalH) / 2
        // 혹시 넘치면 사용영역 안으로 클램프
        y = max(vf.origin.y, min(y, vf.maxY - totalH))
        setFrame(NSRect(x: x, y: y, width: w, height: totalH), display: true)
        container.setFrameSize(NSSize(width: w, height: totalH))
        layoutLauncher(windowWidth: w)
        trigger?.reposition(onLeft: onLeft, to: screen)
    }

    // 바 정리 시 트리거 창·타이머도 함께 정리 (rebuildBars가 orderOut 호출)
    override func orderOut(_ sender: Any?) {
        revealTimer?.invalidate(); revealTimer = nil
        hideTimer?.invalidate(); hideTimer = nil
        exitWatchdog?.invalidate(); exitWatchdog = nil
        trigger?.orderOut(nil)
        trigger = nil
        super.orderOut(sender)
    }

    // 런처 핸들 위치 계산 — 상단 고정(앱 탭 바로 아래), 아래로 뽑힘.
    private func layoutLauncher(windowWidth: CGFloat) {
        guard let launcher = launcher else { return }
        let topY = launcherTopY()
        let lx = onLeft ? 0 : (windowWidth - collapsedW)
        // 상단 y 고정, 높이만 달라짐 → 아래로 확장
        let idle = NSRect(x: lx, y: topY, width: collapsedW, height: launcherIdleH)
        let hover = NSRect(x: lx, y: topY, width: collapsedW, height: launcherHoverH)
        launcher.setLayout(idle: idle, hover: hover)
    }

    private func rebuildTabs() {
        hoveredIndex = nil
        tabs.forEach { $0.removeFromSuperview() }
        tabs.removeAll()

        let totalH = totalHeight()
        container.setFrameSize(NSSize(width: collapsedW, height: totalH))

        // 앱 탭 (런처는 init에서 만든 독립 뷰)
        for (i, app) in apps.enumerated() {
            let tab = TabView(app: app, onLeft: onLeft,
                              displayID: displayID, tracker: tracker,
                              collapsedW: collapsedW, expandedW: expandedW, height: tabHeight,
                              scale: scale)
            tab.frame = tabFrame(index: i, expanded: false, windowWidth: collapsedW)
            tab.setExpanded(false)
            tab.onDidActivate = { [weak self] in self?.setHovered(nil) }
            container.addSubview(tab)
            tabs.append(tab)
        }
        // 런처는 최상단 유지
        if let launcher = launcher { container.addSubview(launcher) }
        applyTabStacking()
        layoutLauncher(windowWidth: collapsedW)
    }

    // 쌓임 방향 — 위 탭(작은 index)이 앞 → 아래 탭이 위 탭 밑으로 묻힘.
    // (런처는 zPosition 50으로 항상 최상단)
    private func applyTabStacking() {
        let n = tabs.count
        for (i, t) in tabs.enumerated() {
            t.layer?.zPosition = CGFloat(n - i)   // index 0(맨 위) = 가장 큰 z = 앞
        }
    }

    private func tabFrame(index: Int, expanded: Bool, windowWidth: CGFloat) -> NSRect {
        let tw = expanded ? expandedW : collapsedW
        let tx = onLeft ? 0 : (windowWidth - tw)
        let gap: CGFloat = (fixedCount > 0 && index >= fixedCount) ? sepGap : 0
        let ty = CGFloat(index) * (tabHeight - tabOverlap) + gap
        return NSRect(x: tx, y: ty, width: tw, height: tabHeight)
    }

    // MARK: - 호버 라우팅 (hitTest 기반 — z-order 존중, 겹침 정확)

    // 컨테이너 좌표계 포인트에서 "가장 앞의 뷰"를 찾아 호버 대상 결정.
    // 서브뷰 배열 역순(뒤→앞의 반대) = 앞에 있는 것부터 검사.
    private func routeHover(at p: NSPoint) {
        // 바 안으로 (돌아)들어옴 → 예약된 닫힘 취소 (끈끈한 유지)
        if hideTimer != nil { hideTimer?.invalidate(); hideTimer = nil }
        // 런처가 최전면(마지막 서브뷰) — 먼저 검사
        if let launcher = launcher, launcher.frame.contains(p) {
            if hoveredIndex != nil { setHovered(nil) }   // 앱 확장 접기
            launcher.expand()
            return
        }
        // 앱 탭으로 넘어갈 땐 런처를 부드럽게 접음 (아래로 확장이라 겹침 충돌 없음)
        if launcher?.isExpanded == true { launcher?.collapse(animated: true) }

        // 앱 탭: 위 탭(작은 index)이 앞이므로 0→n 순으로 검사, 겹침 구간은 앞(위) 탭이 차지.
        // 호버 판정은 탭의 세로 대역 × "현재 창 전체 폭"으로 넓힘 →
        // 확장(105폭) 중에도 넓은 카드 영역에서 상하 이동만으로 옆 탭으로 자연스럽게 넘어감.
        let w = frame.width
        for i in 0..<tabs.count {
            let f = tabs[i].frame
            let hit = NSRect(x: 0, y: f.minY, width: w, height: f.height)
            if hit.contains(p) { setHovered(i); return }
        }
        // 어느 탭에도 안 걸리면(내부 빈 영역 등) 현재 호버 유지
    }

    private func hoverExitAll() {
        setHovered(nil)
        launcher?.collapse()
        if transparentHover { scheduleHide() }   // 투명 모드: 벗어나면 (이음새는 유예 후) 숨김
    }

    // MARK: - 호버 확장/축소

    private func setHovered(_ index: Int?) {
        guard index != hoveredIndex else { return }
        let old = hoveredIndex
        hoveredIndex = index

        if old == nil, let i = index {
            expandFromCollapsed(i)
        } else if index == nil, let o = old {
            collapseToIdle(o)
        } else if let o = old, let i = index {
            switchHover(from: o, to: i)
        }
    }

    private func expandFromCollapsed(_ i: Int) {
        guard i < tabs.count else { return }
        setWindowWidth(expandedW)
        for (j, tab) in tabs.enumerated() where j != i {
            tab.frame = tabFrame(index: j, expanded: false, windowWidth: expandedW)
        }
        let start = tabFrame(index: i, expanded: false, windowWidth: expandedW)
        let end = tabFrame(index: i, expanded: true, windowWidth: expandedW)
        let tab = tabs[i]
        tab.frame = start
        tab.setExpanded(true)
        // zPosition 스택 유지(위 탭이 앞) → 확장 카드는 위 이웃 밑에서 나오듯 뽑히고,
        // 아래 이웃은 카드 밑으로 묻힘 = 대기 상태의 겹침 규칙과 동일
        animate(tab, to: end)
    }

    private func collapseToIdle(_ o: Int) {
        guard o < tabs.count else { return }
        let tab = tabs[o]
        tab.setExpanded(false)
        let mid = tabFrame(index: o, expanded: false, windowWidth: expandedW)
        animate(tab, to: mid) { [weak self] in
            guard let self = self, self.hoveredIndex == nil else { return }
            self.setWindowWidth(self.collapsedW)
            for (j, t) in self.tabs.enumerated() {
                t.frame = self.tabFrame(index: j, expanded: false, windowWidth: self.collapsedW)
            }
            self.applyTabStacking()   // 쌓임 방향 유지(위 탭 앞)
        }
    }

    private func switchHover(from o: Int, to i: Int) {
        guard o < tabs.count, i < tabs.count else { return }
        let oldTab = tabs[o]
        oldTab.setExpanded(false)
        animate(oldTab, to: tabFrame(index: o, expanded: false, windowWidth: expandedW))

        let newTab = tabs[i]
        newTab.setExpanded(true)
        animate(newTab, to: tabFrame(index: i, expanded: true, windowWidth: expandedW))
    }

    private func animate(_ view: NSView, to frame: NSRect, completion: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.13
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            view.animator().frame = frame
        }, completionHandler: completion)
    }

    private func setWindowWidth(_ w: CGFloat) {
        guard let screen = screenForThisBar() else { return }
        let sf = screen.frame
        let f = frame
        let x = onLeft ? sf.minX : sf.maxX - w
        setFrame(NSRect(x: x, y: f.origin.y, width: w, height: f.height), display: true)
        container.setFrameSize(NSSize(width: w, height: f.height))
        layoutLauncher(windowWidth: w)   // 창 폭 변할 때 런처도 엣지로
    }

    private func screenForThisBar() -> NSScreen? {
        NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        })
    }
}

// MARK: - 바 컨테이너 (창 이탈 감지)

class BarContainerView: NSView {
    var onExitBar: (() -> Void)?
    var onMouseMoved: ((NSPoint) -> Void)?   // 컨테이너 좌표계 포인트
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        // mouseMoved까지 받아서 hitTest 기반 호버 판정 (z-order 존중 → 겹침 정확)
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        // 창 리사이즈로 인한 오발화 방지 — 실제로 창 밖일 때만 축소
        guard let win = window else { return }
        if !win.frame.contains(NSEvent.mouseLocation) {
            onExitBar?()
        }
    }
}

// MARK: - 탭 하나 (평소=세로텍스트 28px / 확장=아이콘+이름 105px)
// 두 콘텐츠를 미리 만들어 두고 표시만 전환. 확장 콘텐츠는 105 고정 배치 + 엣지 앵커.

class TabView: NSView {

    private var app: AppOnScreen
    private let onLeft: Bool
    private let displayID: CGDirectDisplayID
    private weak var tracker: WindowTracker?

    private let collapsedW: CGFloat
    private let expandedW: CGFloat
    private let height: CGFloat
    private let sizeScale: CGFloat   // 탭 크기 배율 (1.0/1.1/1.25/1.5)

    // 대기 = 진회색(통일), 호버 확장 = 슬레이트 그레이(차별화)
    private let idleColor = NSColor(calibratedRed: 0x3A/255, green: 0x3A/255, blue: 0x3C/255, alpha: 0.95)
    private let hoverColor = NSColor(calibratedRed: 0x70/255, green: 0x80/255, blue: 0x90/255, alpha: 0.98)
    // 런처 탭은 무채색 대신 살짝 파란톤으로 "액션"임을 구분
    private let launcherColor = NSColor(calibratedRed: 0x3A/255, green: 0x46/255, blue: 0x60/255, alpha: 0.96)

    private let isLauncher: Bool
    var launcherAction: ((NSEvent) -> Void)?

    var onDidActivate: (() -> Void)?

    private var collapsedContent: NSView!
    private var expandedContent: NSView!

    // 배율 적용 여백 (겹침 위쪽 8, 아래 여백 5 기준)
    private var topInset: CGFloat { 8 * sizeScale }
    private var bottomInset: CGFloat { 5 * sizeScale }
    private var cornerCollapsed: CGFloat { 12 * sizeScale }
    private var cornerExpanded: CGFloat { 16 * sizeScale }

    init(app: AppOnScreen, onLeft: Bool,
         displayID: CGDirectDisplayID, tracker: WindowTracker?,
         collapsedW: CGFloat, expandedW: CGFloat, height: CGFloat, scale: CGFloat,
         isLauncher: Bool = false) {
        self.app = app
        self.onLeft = onLeft
        self.displayID = displayID
        self.tracker = tracker
        self.collapsedW = collapsedW
        self.expandedW = expandedW
        self.height = height
        self.sizeScale = scale
        self.isLauncher = isLauncher
        super.init(frame: NSRect(x: 0, y: 0, width: collapsedW, height: height))

        wantsLayer = true
        // 레티나(2x/3x) 해상도에 맞춰 레이어를 고품질로 그려 모서리·곡선 매끄럽게
        let bScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = bScale
        layer?.rasterizationScale = bScale
        layer?.allowsEdgeAntialiasing = true
        if let g = gradientLayer {
            g.contentsScale = bScale
            applyGradient(expanded: false)
            g.startPoint = CGPoint(x: 0.5, y: 0)
            g.endPoint = CGPoint(x: 0.5, y: 1)
            g.borderWidth = 1.0
            g.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            g.cornerRadius = cornerCollapsed
            g.maskedCorners = onLeft
                ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
                : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            // B: 겹침 seam 강조 — 앞(아래 index) 탭이 뒤 탭 위로 또렷한 그림자.
            g.shadowColor = NSColor.black.cgColor
            g.shadowOpacity = 0.5
            g.shadowOffset = CGSize(width: onLeft ? 1 : -1, height: 3 * sizeScale)
            g.shadowRadius = 3 * sizeScale
        }

        buildContents()
        applyDim(expanded: false)
    }

    // 꺼진 고정 앱은 흐리게 (호버 확장 시엔 덜 흐리게)
    private func applyDim(expanded: Bool) {
        alphaValue = app.running ? 1 : (expanded ? 0.85 : 0.45)
    }

    override func makeBackingLayer() -> CALayer { CAGradientLayer() }
    private var gradientLayer: CAGradientLayer? { layer as? CAGradientLayer }

    // 모니터 이동 등으로 화면 배율이 바뀌면 레이어 해상도 다시 맞춤 (계단현상 방지)
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2.0
        layer?.contentsScale = s
        layer?.rasterizationScale = s
        gradientLayer?.contentsScale = s
    }

    // 레이어 형태(둥근 사각형)에 딱 맞는 그림자 path → 알파 기반보다 선명·매끈
    override func layout() {
        super.layout()
        guard let g = gradientLayer else { return }
        g.shadowPath = CGPath(roundedRect: bounds,
                              cornerWidth: g.cornerRadius, cornerHeight: g.cornerRadius,
                              transform: nil)
    }

    // A: 세로 그라데이션 (위 밝게 / 아래 어둡게)로 층 입체감
    private func applyGradient(expanded: Bool) {
        guard let g = gradientLayer else { return }
        let base = expanded ? hoverColor : (isLauncher ? launcherColor : idleColor)
        let top = base.blended(withFraction: 0.10, of: .white) ?? base
        let bottom = base.blended(withFraction: 0.14, of: .black) ?? base
        g.colors = [top.cgColor, bottom.cgColor]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // 확장/축소 콘텐츠를 미리 만들어 넣고 엣지에 앵커 (autoresizing으로 폭 변화에 추종)
    private func buildContents() {
        let hug: NSView.AutoresizingMask = onLeft ? [.maxXMargin] : [.minXMargin]

        // 평소(세로 텍스트) — 28×height, 엣지 앵커. flipped로 TabView와 좌표계 통일(위=y작음)
        let cx: CGFloat = onLeft ? 0 : bounds.width - collapsedW
        collapsedContent = FlippedHost(frame: NSRect(x: cx, y: 0, width: collapsedW, height: height))
        collapsedContent.autoresizingMask = hug
        addSubview(collapsedContent)
        buildCollapsed(into: collapsedContent)

        // 확장(아이콘+이름) — 105×height, 엣지 앵커
        let ex: CGFloat = onLeft ? 0 : bounds.width - expandedW
        expandedContent = FlippedHost(frame: NSRect(x: ex, y: 0, width: expandedW, height: height))
        expandedContent.autoresizingMask = hug
        addSubview(expandedContent)
        buildExpanded(into: expandedContent)
        expandedContent.isHidden = true
    }

    func setExpanded(_ exp: Bool) {
        collapsedContent.isHidden = exp
        expandedContent.isHidden = !exp
        gradientLayer?.cornerRadius = exp ? cornerExpanded : cornerCollapsed
        applyGradient(expanded: exp)
        applyDim(expanded: exp)
        // 테두리는 은은하게 (흰 배경에서 밝은 테두리가 튀지 않게) — 형태는 그림자가 잡음
        gradientLayer?.borderColor = exp
            ? NSColor.white.withAlphaComponent(0.16).cgColor
            : NSColor.white.withAlphaComponent(0.10).cgColor
    }

    // 앱 데이터 갱신 (재생성 없이). 이름 바뀌면 콘텐츠만 다시 그림.
    func updateApp(_ newApp: AppOnScreen) {
        let nameChanged = newApp.name != app.name
        app = newApp
        if nameChanged {
            collapsedContent.subviews.forEach { $0.removeFromSuperview() }
            expandedContent.subviews.forEach { $0.removeFromSuperview() }
            buildCollapsed(into: collapsedContent)
            buildExpanded(into: expandedContent)
        }
    }

    // MARK: 평소(세로 텍스트)

    private func buildCollapsed(into host: NSView) {
        if isLauncher {
            addLauncherIcon(into: host, size: 18 * sizeScale)
            return
        }
        let display = collapsedName(app.name)
        if containsCJK(display) {
            addUprightLabel(display, into: host)
        } else {
            let rotated = RotatedTextView(text: display,
                                          baseFont: AppFonts.rotatedLatin(14 * sizeScale),
                                          color: .white, hostBounds: host.bounds,
                                          topInset: topInset, bottomInset: bottomInset)
            rotated.autoresizingMask = [.width, .height]
            host.addSubview(rotated)
        }
    }

    private func collapsedName(_ name: String) -> String {
        let stripped = name.components(separatedBy: .whitespaces).joined()
        let cjk = containsCJK(stripped)
        let limit = cjk ? 12 : 20
        if stripped.count <= limit { return stripped }
        return String(stripped.prefix(limit - 1)) + "…"
    }

    private func addUprightLabel(_ text: String, into host: NSView) {
        let count = CGFloat(text.count)
        let maxUsable = host.bounds.height - topInset - bottomInset
        var letterH: CGFloat = 18 * sizeScale
        if count * letterH > maxUsable { letterH = max(10 * sizeScale, maxUsable / count) }
        let fontSize = max(9, letterH * 0.72)
        let totalH = count * letterH
        var y = topInset + (maxUsable - totalH) / 2
        for ch in text {
            let label = NSTextField(labelWithString: String(ch))
            label.font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
            label.textColor = .white
            label.alignment = .center
            label.isBezeled = false; label.drawsBackground = false
            label.isEditable = false; label.isSelectable = false
            label.frame = NSRect(x: 0, y: y, width: host.bounds.width, height: letterH)
            host.addSubview(label)
            y += letterH
        }
    }

    // MARK: 확장(아이콘 + 가로 이름) — host는 105×height 고정

    // 런처 심볼(가져오기 트레이) — 중앙 배치
    private func addLauncherIcon(into host: NSView, size: CGFloat) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        let img = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: "불러오기")?
            .withSymbolConfiguration(cfg)
        let iv = NSImageView(frame: NSRect(x: (host.bounds.width - size - 6) / 2,
                                           y: (host.bounds.height - size) / 2,
                                           width: size + 6, height: size))
        iv.image = img
        iv.contentTintColor = .white
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        host.addSubview(iv)
    }

    private func buildExpanded(into host: NSView) {
        if isLauncher {
            buildLauncherExpanded(into: host)
            return
        }
        let side = host.bounds.width   // 105 * scale
        let iconSize: CGFloat = 44 * sizeScale
        let gap: CGFloat = 5 * sizeScale       // 아이콘-이름 간격
        let labelH: CGFloat = 18 * sizeScale   // 한 줄
        // 아이콘 + 이름 블록을 상하 정중앙에 배치 (host는 flipped: y 아래로 증가)
        let blockH = iconSize + gap + labelH
        let top = (host.bounds.height - blockH) / 2

        let iconImg = (app.icon ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil))?.copy() as? NSImage
        iconImg?.size = NSSize(width: iconSize, height: iconSize)
        let iv = NSImageView(frame: NSRect(x: (side - iconSize) / 2, y: top, width: iconSize, height: iconSize))
        iv.image = iconImg
        host.addSubview(iv)

        // 앱 이름 — 한 줄 고정, 좌우 중앙. 영문은 Noto 이탤릭(한글은 시스템 폰트 자동 폴백)
        let lbl = NSTextField(labelWithString: app.name)
        lbl.font = AppFonts.rotatedLatin(14 * sizeScale)
        lbl.textColor = .white
        lbl.alignment = .center
        lbl.isBezeled = false; lbl.drawsBackground = false
        lbl.isEditable = false; lbl.isSelectable = false
        lbl.maximumNumberOfLines = 1
        lbl.lineBreakMode = .byTruncatingTail
        lbl.frame = NSRect(x: 3, y: top + iconSize + gap, width: side - 6, height: labelH)
        host.addSubview(lbl)
    }

    // 런처 확장 — 심볼 + "불러오기"
    private func buildLauncherExpanded(into host: NSView) {
        let side = host.bounds.width
        let iconSize: CGFloat = 34 * sizeScale
        let gap: CGFloat = 6 * sizeScale
        let labelH: CGFloat = 18 * sizeScale
        let blockH = iconSize + gap + labelH
        let top = (host.bounds.height - blockH) / 2

        let cfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .semibold)
        let img = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: "불러오기")?
            .withSymbolConfiguration(cfg)
        let iv = NSImageView(frame: NSRect(x: (side - iconSize - 8) / 2, y: top, width: iconSize + 8, height: iconSize))
        iv.image = img
        iv.contentTintColor = .white
        iv.imageScaling = .scaleProportionallyUpOrDown
        host.addSubview(iv)

        let lbl = NSTextField(labelWithString: Lang.t("불러오기", "Bring"))
        lbl.font = NSFont.systemFont(ofSize: 12 * sizeScale, weight: .semibold)
        lbl.textColor = .white
        lbl.alignment = .center
        lbl.isBezeled = false; lbl.drawsBackground = false
        lbl.isEditable = false; lbl.isSelectable = false
        lbl.maximumNumberOfLines = 1
        lbl.lineBreakMode = .byTruncatingTail
        lbl.frame = NSRect(x: 3, y: top + iconSize + gap, width: side - 6, height: labelH)
        host.addSubview(lbl)
    }

    private func containsCJK(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0xAC00...0xD7A3).contains(v) { return true }
            if (0x1100...0x11FF).contains(v) { return true }
            if (0x4E00...0x9FFF).contains(v) { return true }
            if (0x3040...0x30FF).contains(v) { return true }
        }
        return false
    }

    // MARK: 클릭 (호버는 IndexBar가 hitTest로 중앙 라우팅)

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if isLauncher {
            launcherAction?(event)
            onDidActivate?()
            return
        }
        if let win = app.windows.first {
            // 이 모니터에 창 있음 → 제자리 앞으로
            WindowActivator.raise(pid: win.pid, windowID: win.windowID)
            tracker?.markActivated(bundleID: app.bundleID, displayID: displayID)
        } else if app.fixed {
            // 고정 탭: 다른 모니터 창이면 끌어오고, 꺼져 있으면 실행해서 이 모니터로
            bringHere(app.elsewhere.first?.win)
        }
        onDidActivate?()
    }

    private var thisScreen: NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }
    }

    // 창을 이 모니터로 끌어오기 (win 없으면 앱 단위 — 꺼져 있으면 실행)
    private func bringHere(_ win: WindowRef?) {
        guard let screen = thisScreen else { return }
        if let w = win {
            WindowMover.move(pid: w.pid, windowID: w.windowID, to: screen)
        } else {
            WindowMover.activate(bundleId: app.bundleID, screen: screen)
        }
        tracker?.markActivated(bundleID: app.bundleID, displayID: displayID)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak tracker] in tracker?.refreshNow() }
    }

    override func rightMouseDown(with event: NSEvent) {
        if isLauncher {
            launcherAction?(event)
            onDidActivate?()
            return
        }
        // 메뉴는 windowID(생성 순) 오름차순으로 고정 → 활성화로 z-order 바뀌어도 순서 유지.
        let menu = NSMenu()
        for win in app.windows.sorted(by: { $0.windowID < $1.windowID }) {
            let item = NSMenuItem(title: win.title, action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = win.windowID
            menu.addItem(item)
        }
        if app.fixed {
            if !app.elsewhere.isEmpty {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                let header = NSMenuItem(title: Lang.t("다른 모니터에서 가져오기", "Bring from another monitor"), action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
                for e in app.elsewhere.sorted(by: { $0.win.windowID < $1.win.windowID }) {
                    let item = NSMenuItem(title: "[M\(e.mon)] \(e.win.title)", action: #selector(pickElsewhere(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = e.win.windowID
                    menu.addItem(item)
                }
            } else if !app.running {
                let item = NSMenuItem(title: Lang.t("실행해서 이 모니터에 열기", "Launch on this monitor"), action: #selector(launchHere), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let fixedList = Settings.shared.fixedTabs(for: displayID)
        if app.fixed {
            if let i = fixedList.firstIndex(of: app.bundleID) {
                if i > 0 { addMenuAction(menu, Lang.t("위로 옮기기", "Move up"), #selector(fixedMoveUp)) }
                if i < fixedList.count - 1 { addMenuAction(menu, Lang.t("아래로 옮기기", "Move down"), #selector(fixedMoveDown)) }
            }
            addMenuAction(menu, Lang.t("이 모니터에서 고정 해제", "Unpin from this monitor"), #selector(unpinHere))
        } else {
            addMenuAction(menu, Lang.t("이 모니터에 고정", "Pin to this monitor"), #selector(pinHere))
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func addMenuAction(_ menu: NSMenu, _ title: String, _ sel: Selector) {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard let wid = sender.representedObject as? CGWindowID,
              let win = app.windows.first(where: { $0.windowID == wid }) else { return }
        WindowActivator.raise(pid: win.pid, windowID: win.windowID)
        tracker?.markActivated(bundleID: app.bundleID, displayID: displayID)
        onDidActivate?()
    }

    @objc private func pickElsewhere(_ sender: NSMenuItem) {
        guard let wid = sender.representedObject as? CGWindowID,
              let e = app.elsewhere.first(where: { $0.win.windowID == wid }) else { return }
        bringHere(e.win)
        onDidActivate?()
    }

    @objc private func launchHere() { bringHere(nil); onDidActivate?() }

    private func fixedChanged() {
        let did = displayID, bid = app.bundleID
        Log.tracker("FIXED     \(app.name) 고정 탭 변경 → \(Settings.label(did)): \(Settings.shared.fixedTabs(for: did))  [\(bid)]")
        onDidActivate?()
        tracker?.refreshNow()
    }
    @objc private func pinHere()   { Settings.shared.addFixed(app.bundleID, for: displayID); fixedChanged() }
    @objc private func unpinHere() { Settings.shared.removeFixed(app.bundleID, for: displayID); fixedChanged() }
    @objc private func fixedMoveUp()   { Settings.shared.moveFixed(app.bundleID, by: -1, for: displayID); fixedChanged() }
    @objc private func fixedMoveDown() { Settings.shared.moveFixed(app.bundleID, by: 1, for: displayID); fixedChanged() }
}

// content host — TabView와 같은 flipped 좌표계(위=y작음)로 통일해
// 세로 한글(위→아래)·아이콘 상단·이름 하단이 뒤집히지 않게 함.
class FlippedHost: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 런처 핸들 (바 맨 아래 독립 뷰)
// 대기: 28×28 (상단 좌우 모따기 / 하단 직각, 진한 색). 호버: 세로로 뽑혀나와(28×hoverH)
// 아이콘 + "불러오기" 등장. masksToBounds로 성장하며 콘텐츠가 드러나는 리빌 효과.
class LauncherHandle: NSView {
    var onClick: ((NSEvent) -> Void)?

    private let onLeft: Bool
    private let scale: CGFloat
    private let idleH: CGFloat
    private let hoverH: CGFloat
    private let idleColor = NSColor(calibratedRed: 0x28/255, green: 0x28/255, blue: 0x2C/255, alpha: 0.98)
    private let hoverColor = NSColor(calibratedRed: 0x70/255, green: 0x80/255, blue: 0x90/255, alpha: 0.98)

    private var idleFrame: NSRect = .zero
    private var hoverFrame: NSRect = .zero
    private(set) var isExpanded = false
    private var isCollapsing = false   // 축소 애니메이션 진행 중

    init(onLeft: Bool, scale: CGFloat, width: CGFloat, idleH: CGFloat, hoverH: CGFloat) {
        self.onLeft = onLeft; self.scale = scale; self.idleH = idleH; self.hoverH = hoverH
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: idleH))
        wantsLayer = true
        layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.masksToBounds = true   // 성장하며 콘텐츠 드러나게 (뽑힘 리빌)
        layer?.backgroundColor = idleColor.cgColor
        layer?.cornerRadius = 8 * scale
        // 화면 엣지 쪽 상단만 직각(플러시), 나머지 3개(반대쪽 상단·좌우 하단) 모따기.
        // flipped 레이어: minY=상단. 오른쪽 바 → 우상단만 직각, 왼쪽 바 → 좌상단만 직각.
        layer?.maskedCorners = onLeft
            ? [.layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]   // 좌상단 직각
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]   // 우상단 직각
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        buildContent(expanded: false)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setLayout(idle: NSRect, hover: NSRect) {
        idleFrame = idle; hoverFrame = hover
        let target = isExpanded ? hover : idle
        // 축소 애니메이션 중이면 프레임을 snap하지 않고 새 목표로 부드럽게 재조준(튕김 방지)
        if isCollapsing {
            animate(to: target) { [weak self] in self?.isCollapsing = false }
        } else {
            frame = target
        }
    }

    // MARK: 콘텐츠 (대기=아이콘만 / 호버=아이콘+세로"불러오기")

    private func buildContent(expanded: Bool) {
        subviews.forEach { $0.removeFromSuperview() }
        layer?.backgroundColor = (expanded ? hoverColor : idleColor).cgColor
        expanded ? buildExpandedContent() : buildIdleContent()
    }

    private func symbolView(_ size: CGFloat) -> NSImageView {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        let iv = NSImageView()
        iv.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: "불러오기")?
            .withSymbolConfiguration(cfg)
        iv.contentTintColor = .white
        iv.imageScaling = .scaleProportionallyUpOrDown
        return iv
    }

    private func buildIdleContent() {
        let s = 15 * scale
        let iv = symbolView(s)
        iv.frame = NSRect(x: (bounds.width - s - 4) / 2, y: (idleH - s) / 2, width: s + 4, height: s)
        iv.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(iv)
    }

    private func buildExpandedContent() {
        // hoverH 기준 상단 앵커: 아이콘 위 + "불러오기" 세로. 성장하며 위에서부터 드러남.
        let s = 18 * scale
        let iv = symbolView(s)
        iv.frame = NSRect(x: (bounds.width - s - 4) / 2, y: 10 * scale, width: s + 4, height: s)
        addSubview(iv)

        let letterH = 15 * scale
        var y = 10 * scale + s + 5 * scale
        for ch in "불러오기" {
            let lbl = NSTextField(labelWithString: String(ch))
            lbl.font = NSFont.systemFont(ofSize: 11 * scale, weight: .semibold)
            lbl.textColor = .white
            lbl.alignment = .center
            lbl.isBezeled = false; lbl.drawsBackground = false
            lbl.isEditable = false; lbl.isSelectable = false
            lbl.frame = NSRect(x: 0, y: y, width: bounds.width, height: letterH)
            addSubview(lbl)
            y += letterH
        }
    }

    // MARK: 호버 (세로 뽑힘) — 트리거는 IndexBar가 hitTest로 중앙 라우팅

    func expand() {
        guard !isExpanded else { return }
        isExpanded = true
        layer?.zPosition = 60
        buildContent(expanded: true)   // hoverH 기준 배치 (masksToBounds가 클리핑)
        animate(to: hoverFrame)
    }

    func collapse(animated: Bool = true) {
        guard isExpanded else { return }
        isExpanded = false
        buildContent(expanded: false)   // 미리 idle 콘텐츠로 (튕김 방지)
        layer?.zPosition = 50
        if animated {
            isCollapsing = true
            animate(to: idleFrame) { [weak self] in self?.isCollapsing = false }
        } else {
            isCollapsing = false
            frame = idleFrame
        }
    }

    override func mouseDown(with event: NSEvent) { onClick?(event) }
    override func rightMouseDown(with event: NSEvent) { onClick?(event) }

    private func animate(to f: NSRect, completion: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().frame = f
        }, completionHandler: completion)
    }
}

// MARK: - 옆으로 눕힌 텍스트 (영문/숫자용, 아래→위)

class RotatedTextView: NSView {
    private let text: String
    private let baseFont: NSFont
    private let color: NSColor
    private let topInset: CGFloat
    private let bottomInset: CGFloat

    init(text: String, baseFont: NSFont, color: NSColor, hostBounds: NSRect,
         topInset: CGFloat, bottomInset: CGFloat) {
        self.text = text
        self.baseFont = baseFont
        self.color = color
        self.topInset = topInset
        self.bottomInset = bottomInset
        super.init(frame: hostBounds)
        wantsLayer = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let effectiveHeight = bounds.height - topInset - bottomInset
        let effectiveCenterY = bottomInset + effectiveHeight / 2
        let maxTextWidth = effectiveHeight
        let minSize: CGFloat = 8

        var currentFont = baseFont
        var attr = makeAttr(font: currentFont)
        while attr.size().width > maxTextWidth && currentFont.pointSize > minSize {
            // 같은 폰트(패밀리·이탤릭) 유지하며 크기만 축소
            let smaller = NSFont(descriptor: currentFont.fontDescriptor, size: currentFont.pointSize - 0.5)
            currentFont = smaller ?? currentFont
            attr = makeAttr(font: currentFont)
            if smaller == nil { break }
        }
        let textSize = attr.size()

        ctx.saveGState()
        ctx.translateBy(x: bounds.width / 2, y: effectiveCenterY)
        ctx.rotate(by: .pi / 2)
        ctx.translateBy(x: -textSize.width / 2, y: -textSize.height / 2)
        attr.draw(at: .zero)
        ctx.restoreGState()
    }

    private func makeAttr(font: NSFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }
}

// MARK: - 투명 호버용 엣지 트리거 창
// 엣지에 붙는 얇은 투명 스트립(전체 높이). 마우스가 닿으면 onEnter 발화 → 바 reveal.
class EdgeTriggerWindow: NSWindow {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private let stripW: CGFloat = 10

    init(onLeft: Bool, screen: NSScreen) {
        super.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        let v = TriggerView(frame: .zero)
        v.onEnter = { [weak self] in self?.onEnter?() }
        v.onExit = { [weak self] in self?.onExit?() }
        contentView = v
        reposition(onLeft: onLeft, to: screen)
        orderFrontRegardless()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func reposition(onLeft: Bool, to screen: NSScreen) {
        let f = screen.frame
        let x = onLeft ? f.minX : f.maxX - stripW
        setFrame(NSRect(x: x, y: f.minY, width: stripW, height: f.height), display: true)
    }
}

class TriggerView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}
