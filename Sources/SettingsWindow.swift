import Cocoa
import UniformTypeIdentifiers

// 툴바 탭형 설정 창 (macOS 시스템 설정 스타일)
// 탭: 모니터 / 고정 앱 / 일반. 즉답 실행(일시정지·재시작·종료)은 메뉴바에 남김.
final class SettingsWindowController: NSWindowController, NSToolbarDelegate {

    // 설정 변경 시 바 즉시 반영용 (AppDelegate 주입)
    var onSettingsChanged: (() -> Void)?
    // 진단 로그 열기 (AppDelegate 주입)
    var onOpenLog: (() -> Void)?

    private let container = NSView()
    private var currentPane: NSView?

    private let tabMonitors = NSToolbarItem.Identifier("monitors")
    private let tabFixed   = NSToolbarItem.Identifier("fixed")
    private let tabPinned  = NSToolbarItem.Identifier("pinned")
    private let tabGeneral = NSToolbarItem.Identifier("general")
    private var currentID: NSToolbarItem.Identifier

    private let scaleChoices: [(title: String, value: Double)] = {
        var arr: [(String, Double)] = [(Lang.t("자동", "Auto"), 0)]
        for v in Settings.scaleOptions { arr.append(("\(Int(v * 100))%", v)) }
        return arr
    }()

    init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = Lang.t("IndexTab 설정", "IndexTab Settings")
        if #available(macOS 11.0, *) { win.toolbarStyle = .preference }
        win.isReleasedWhenClosed = false
        win.center()
        currentID = tabMonitors
        super.init(window: win)

        win.contentView = container

        let toolbar = NSToolbar(identifier: "IndexTabSettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = tabMonitors
        win.toolbar = toolbar

        selectPane(tabMonitors)
    }

    required init?(coder: NSCoder) { fatalError() }

    // 창 표시 (현재 탭 새로 그려 최신 상태 반영)
    func present() {
        selectPane(currentID)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - 툴바

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        item.action = #selector(toolbarClicked(_:))
        switch id {
        case tabMonitors:
            item.label = Lang.t("모니터", "Monitors")
            item.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
        case tabFixed:
            item.label = Lang.t("고정 탭", "Pinned Tabs")
            item.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        case tabPinned:
            item.label = Lang.t("런처 고정", "Launcher Pins")
            item.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)
        default:
            item.label = Lang.t("일반", "General")
            item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        }
        return item
    }

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [tabMonitors, tabFixed, tabPinned, tabGeneral] }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [tabMonitors, tabFixed, tabPinned, tabGeneral] }
    func toolbarSelectableItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [tabMonitors, tabFixed, tabPinned, tabGeneral] }

    @objc private func toolbarClicked(_ sender: NSToolbarItem) {
        selectPane(sender.itemIdentifier)
    }

    private func selectPane(_ id: NSToolbarItem.Identifier) {
        currentID = id
        window?.toolbar?.selectedItemIdentifier = id
        currentPane?.removeFromSuperview()
        let pane: NSView
        switch id {
        case tabFixed:   pane = buildFixedPane()
        case tabPinned:  pane = buildPinnedPane()
        case tabGeneral: pane = buildGeneralPane()
        default:         pane = buildMonitorsPane()
        }
        pane.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pane.topAnchor.constraint(equalTo: container.topAnchor),
            pane.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        currentPane = pane
    }

    // MARK: - 공통 헬퍼

    private func wrapInScroll(_ content: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false

        // flipped 문서 뷰 → 내용이 위에서부터 쌓임 (짧아도 바닥 쏠림 없음)
        let doc = FlippedDocView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            content.topAnchor.constraint(equalTo: doc.topAnchor),
            content.bottomAnchor.constraint(equalTo: doc.bottomAnchor)
        ])
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor)
        ])
        return scroll
    }

    private func vStack(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = spacing
        s.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        return s
    }

    // 카드 내부 한 줄 (좁은 라벨 + 컨트롤)
    private func cardRow(_ label: String, _ control: NSView) -> NSStackView {
        let l = NSTextField(labelWithString: label)
        l.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let s = NSStackView(views: [l, control])
        s.orientation = .horizontal
        s.spacing = 8
        s.alignment = .centerY
        return s
    }

    // 셀들을 좌우 2칸씩 묶어 가로 줄로 만든 뒤 세로로 쌓기 위한 줄 배열 반환
    private func twoColumnRows(_ cells: [NSView], spacing: CGFloat = 14) -> [NSView] {
        var rows: [NSView] = []
        var i = 0
        while i < cells.count {
            var group = [cells[i]]
            if i + 1 < cells.count { group.append(cells[i + 1]) }
            let r = NSStackView(views: group)
            r.orientation = .horizontal
            r.alignment = .top
            r.spacing = spacing
            rows.append(r)
            i += 2
        }
        return rows
    }

    // 카드 공통 외형 (다크/라이트 자동 대응 CardView)
    private func makeCard(width: CGFloat, radius: CGFloat, fill: NSColor = .controlBackgroundColor) -> CardView {
        let card = CardView()
        card.fill = fill
        card.stroke = .separatorColor
        card.radius = radius
        card.widthAnchor.constraint(equalToConstant: width).isActive = true
        return card
    }

    // MARK: - 모니터 탭

    private func buildMonitorsPane() -> NSView {
        let items: [(did: CGDirectDisplayID, screen: NSScreen)] = NSScreen.screens.compactMap { s in
            guard let d = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return (d, s)
        }.sorted { Settings.shared.monitorNumber(for: $0.did) < Settings.shared.monitorNumber(for: $1.did) }

        if items.isEmpty {
            let empty = NSTextField(labelWithString: Lang.t("연결된 모니터가 없습니다.", "No monitors detected."))
            return vStack([empty])
        }
        let total = items.count
        var cards = items.map { monitorCard(number: Settings.shared.monitorNumber(for: $0.did), total: total, screen: $0.screen, did: $0.did) }
        // 항상 최소 4칸 배치 — 빈 자리는 안내 placeholder (Mac mini M4 최대 4대)
        if total < 4 {
            for n in (total + 1)...4 { cards.append(placeholderCard(number: n)) }
        }
        let doc = vStack(twoColumnRows(cards), spacing: 14)
        return wrapInScroll(doc)
    }

    // 미연결 모니터 자리 — 점선 느낌의 옅은 박스 + 안내
    private func placeholderCard(number: Int) -> NSView {
        let card = makeCard(width: 270, radius: 8, fill: .clear)   // 빈 슬롯: 투명 배경 + 동일 회색 테두리
        card.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true

        let label = NSTextField(labelWithString: "[M\(number)]  \(Lang.t("연결하면 표시됩니다", "Connect a display"))")
        label.textColor = .tertiaryLabelColor
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.preferredMaxLayoutWidth = 230
        label.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: card.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -12)
        ])
        return card
    }

    private func monitorCard(number: Int, total: Int, screen: NSScreen, did: CGDirectDisplayID) -> NSView {
        let card = makeCard(width: 270, radius: 8)

        let baseName = screen.localizedName.isEmpty ? "\(Lang.t("모니터", "Monitor")) \(number)" : screen.localizedName
        let title = NSTextField(labelWithString: "[M\(number)]  \(baseName)")
        title.font = .systemFont(ofSize: 15, weight: .bold)
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // 번호 재지정 (모니터 2개 이상일 때만) — 선택 시 해당 번호와 스왑
        let numberPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        numberPopup.addItems(withTitles: (1...max(1, total)).map { "M\($0)" })
        numberPopup.selectItem(at: number - 1)
        numberPopup.target = self; numberPopup.action = #selector(changeNumber(_:))
        numberPopup.tag = Int(did)

        let enable = NSButton(checkboxWithTitle: Lang.t("이 모니터에 표시", "Show here"),
                              target: self, action: #selector(changeEnable(_:)))
        enable.state = Settings.shared.isEnabled(for: did) ? .on : .off
        enable.tag = Int(did)

        let side = NSSegmentedControl(labels: [Lang.t("왼쪽", "Left"), Lang.t("오른쪽", "Right")],
                                      trackingMode: .selectOne, target: self, action: #selector(changeSide(_:)))
        side.selectedSegment = Settings.shared.onLeft(for: did) ? 0 : 1
        side.tag = Int(did)

        let scale = NSPopUpButton(frame: .zero, pullsDown: false)
        scale.addItems(withTitles: scaleChoices.map { $0.title })
        let raw = Settings.shared.tabScaleRaw(for: did)
        scale.selectItem(at: scaleChoices.firstIndex(where: { abs($0.value - raw) < 0.001 }) ?? 0)
        scale.target = self; scale.action = #selector(changeScale(_:))
        scale.tag = Int(did)

        let mode = NSSegmentedControl(labels: [Lang.t("항상", "Always"), Lang.t("투명 호버", "Hover")],
                                      trackingMode: .selectOne, target: self, action: #selector(changeMode(_:)))
        mode.selectedSegment = Settings.shared.transparentHover(for: did) ? 1 : 0
        mode.tag = Int(did)

        var rows: [NSView] = [title, enable]
        if total >= 2 { rows.append(cardRow(Lang.t("번호", "No."), numberPopup)) }
        rows.append(cardRow(Lang.t("위치", "Side"), side))
        rows.append(cardRow(Lang.t("크기", "Size"), scale))
        rows.append(cardRow(Lang.t("표시", "Mode"), mode))
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            title.widthAnchor.constraint(equalTo: stack.widthAnchor)   // 제목 전폭 → 가운데 정렬 보이게
        ])
        return card
    }

    @objc private func changeEnable(_ s: NSButton) {
        Settings.shared.setEnabled(s.state == .on, for: CGDirectDisplayID(s.tag)); onSettingsChanged?()
    }
    @objc private func changeSide(_ s: NSSegmentedControl) {
        Settings.shared.setOnLeft(s.selectedSegment == 0, for: CGDirectDisplayID(s.tag)); onSettingsChanged?()
    }
    @objc private func changeScale(_ s: NSPopUpButton) {
        let v = scaleChoices[max(0, s.indexOfSelectedItem)].value
        Settings.shared.setTabScale(v, for: CGDirectDisplayID(s.tag)); onSettingsChanged?()
    }
    @objc private func changeMode(_ s: NSSegmentedControl) {
        Settings.shared.setTransparentHover(s.selectedSegment == 1, for: CGDirectDisplayID(s.tag)); onSettingsChanged?()
    }
    @objc private func changeNumber(_ s: NSPopUpButton) {
        Settings.shared.setMonitorNumber(s.indexOfSelectedItem + 1, for: CGDirectDisplayID(s.tag))
        onSettingsChanged?()
        selectPane(tabMonitors)   // 번호·순서 바뀌었으니 다시 그림
    }

    // MARK: - 고정 탭 (모니터별, 탭 바 맨 위에 항상 같은 자리)

    private func buildFixedPane() -> NSView {
        let note = NSTextField(labelWithString: Lang.t(
            "모니터마다 자주 쓰는 앱을 고정하면 탭 바 맨 위에 항상 같은 순서로 표시돼요. 꺼진 앱은 흐리게 보이고, 누르면 실행해서 이 모니터로 열어요. 다른 모니터에 있는 창은 이 모니터로 끌어와요. 사이드 탭을 오른클릭해서 바로 고정할 수도 있어요.",
            "Pin frequently used apps per monitor. They always appear at the top in the same order. Closed apps are dimmed; clicking launches them here. Windows on other monitors are brought here. You can also pin from a side tab's right-click menu."))
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 540

        let items: [(did: CGDirectDisplayID, screen: NSScreen)] = NSScreen.screens.compactMap { s in
            guard let d = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return (d, s)
        }.sorted { Settings.shared.monitorNumber(for: $0.did) < Settings.shared.monitorNumber(for: $1.did) }
        let cards = items.map { fixedCard(did: $0.did, screen: $0.screen) }
        let stack = vStack([note] + twoColumnRows(cards), spacing: 14)
        return wrapInScroll(stack)
    }

    private func fixedCard(did: CGDirectDisplayID, screen: NSScreen) -> NSView {
        let card = makeCard(width: 270, radius: 8)
        let n = Settings.shared.monitorNumber(for: did)
        let title = NSTextField(labelWithString: "[M\(n)]  \(screen.localizedName)")
        title.font = .systemFont(ofSize: 14, weight: .bold)
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var rows: [NSView] = [title]
        let list = Settings.shared.fixedTabs(for: did)
        if list.isEmpty {
            let empty = NSTextField(labelWithString: Lang.t("고정된 탭 없음", "No pinned tabs"))
            empty.textColor = .tertiaryLabelColor
            rows.append(empty)
        }
        for (i, id) in list.enumerated() {
            rows.append(fixedRow(did: did, bundleID: id, index: i, count: list.count))
        }

        let add = NSButton(title: Lang.t("앱 추가…", "Add…"), target: self, action: #selector(addFixedFromFile(_:)))
        let run = NSButton(title: Lang.t("실행 중에서…", "Running…"), target: self, action: #selector(addFixedFromRunning(_:)))
        for b in [add, run] { b.bezelStyle = .rounded; b.controlSize = .small; b.tag = Int(did) }
        let btns = NSStackView(views: [add, run])
        btns.orientation = .horizontal
        btns.spacing = 6
        rows.append(btns)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            title.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return card
    }

    private func fixedRow(did: CGDirectDisplayID, bundleID: String, index: Int, count: Int) -> NSView {
        let iconView = NSImageView()
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: url.path); icon.size = NSSize(width: 18, height: 18)
            iconView.image = icon
        }
        iconView.widthAnchor.constraint(equalToConstant: 18).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 18).isActive = true

        let name = NSTextField(labelWithString: "\(index + 1). \(appName(bundleID))")
        name.lineBreakMode = .byTruncatingTail
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [iconView, name]
        let tag = "\(did)|\(bundleID)"
        func btn(_ t: String, _ sel: Selector, enabled: Bool = true) -> NSButton {
            let b = NSButton(title: t, target: self, action: sel)
            b.bezelStyle = .inline
            b.isEnabled = enabled
            b.identifier = NSUserInterfaceItemIdentifier(tag)
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
            return b
        }
        views.append(btn("↑", #selector(fixedUp(_:)), enabled: index > 0))
        views.append(btn("↓", #selector(fixedDown(_:)), enabled: index < count - 1))
        views.append(btn("✕", #selector(fixedRemove(_:))))

        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = 6
        s.alignment = .centerY
        s.widthAnchor.constraint(equalToConstant: 246).isActive = true
        return s
    }

    private func parseFixedTag(_ sender: NSButton) -> (CGDirectDisplayID, String)? {
        guard let raw = sender.identifier?.rawValue,
              let bar = raw.firstIndex(of: "|"),
              let did = CGDirectDisplayID(raw[..<bar]) else { return nil }
        return (did, String(raw[raw.index(after: bar)...]))
    }

    private func fixedChanged() {
        onSettingsChanged?()
        selectPane(tabFixed)
    }

    @objc private func fixedUp(_ s: NSButton) {
        guard let (d, b) = parseFixedTag(s) else { return }
        Settings.shared.moveFixed(b, by: -1, for: d); fixedChanged()
    }
    @objc private func fixedDown(_ s: NSButton) {
        guard let (d, b) = parseFixedTag(s) else { return }
        Settings.shared.moveFixed(b, by: 1, for: d); fixedChanged()
    }
    @objc private func fixedRemove(_ s: NSButton) {
        guard let (d, b) = parseFixedTag(s) else { return }
        Settings.shared.removeFixed(b, for: d); fixedChanged()
    }

    @objc private func addFixedFromFile(_ sender: NSButton) {
        let did = CGDirectDisplayID(sender.tag)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = Lang.t("고정 탭으로 추가할 앱 선택", "Choose apps to pin")
        if #available(macOS 11.0, *) { panel.allowedContentTypes = [.application] }
        let userApps = NSHomeDirectory() + "/Applications"
        panel.directoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: userApps) ? userApps : "/Applications")
        if panel.runModal() == .OK {
            for url in panel.urls {
                if let id = Bundle(url: url)?.bundleIdentifier { Settings.shared.addFixed(id, for: did) }
            }
            fixedChanged()
        }
    }

    @objc private func addFixedFromRunning(_ sender: NSButton) {
        let did = CGDirectDisplayID(sender.tag)
        let myBundle = Bundle.main.bundleIdentifier ?? ""
        let already = Set(Settings.shared.fixedTabs(for: did))
        var seen = Set<String>()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .compactMap { app -> NSRunningApplication? in
                guard let id = app.bundleIdentifier, id != myBundle, !already.contains(id) else { return nil }
                return seen.insert(id).inserted ? app : nil
            }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
        let menu = NSMenu()
        if apps.isEmpty {
            let it = NSMenuItem(title: Lang.t("추가할 실행 중 앱이 없습니다", "No running apps to add"), action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it)
        }
        for app in apps {
            guard let id = app.bundleIdentifier else { continue }
            let it = NSMenuItem(title: app.localizedName ?? id, action: #selector(fixedPickRunning(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = "\(did)|\(id)"
            if let icon = app.icon { icon.size = NSSize(width: 16, height: 16); it.image = icon }
            menu.addItem(it)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func fixedPickRunning(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let bar = raw.firstIndex(of: "|"),
              let did = CGDirectDisplayID(raw[..<bar]) else { return }
        Settings.shared.addFixed(String(raw[raw.index(after: bar)...]), for: did)
        fixedChanged()
    }

    // MARK: - 고정 앱 탭
    private func buildPinnedPane() -> NSView {
        let addBtn = NSButton(title: Lang.t("앱 추가...", "Add App..."), target: self, action: #selector(addPinnedApp))
        addBtn.bezelStyle = .rounded
        let runningBtn = NSButton(title: Lang.t("실행 중 앱에서 추가", "Add from Running App"),
                                  target: self, action: #selector(showRunningApps(_:)))
        runningBtn.bezelStyle = .rounded
        let btnRow = NSStackView(views: [addBtn, runningBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 10

        var rows: [NSView] = [btnRow]
        let pins = Settings.shared.pinnedAppList
        if pins.isEmpty {
            let empty = NSTextField(labelWithString: Lang.t("고정된 앱이 없습니다. 자주 쓰는 앱을 추가하면 꺼져 있어도 런처에서 바로 실행돼요.",
                                                            "No pinned apps. Add frequently used apps to launch them from the launcher even when they are closed."))
            empty.textColor = .secondaryLabelColor
            empty.lineBreakMode = .byWordWrapping
            empty.preferredMaxLayoutWidth = 540
            rows.append(empty)
        } else {
            rows.append(contentsOf: twoColumnRows(pins.map { pinnedCell(bundleID: $0) }))
        }
        let stack = vStack(rows, spacing: 10)
        return wrapInScroll(stack)
    }

    private func pinnedCell(bundleID: String) -> NSView {
        let cell = makeCard(width: 270, radius: 6)

        let iconView = NSImageView()
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: url.path); icon.size = NSSize(width: 20, height: 20)
            iconView.image = icon
        }
        iconView.widthAnchor.constraint(equalToConstant: 20).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let name = NSTextField(labelWithString: appName(bundleID))
        name.lineBreakMode = .byTruncatingTail
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let remove = NSButton(title: "✕", target: self, action: #selector(removePinned(_:)))
        remove.bezelStyle = .inline
        remove.setContentHuggingPriority(.required, for: .horizontal)
        remove.setContentCompressionResistancePriority(.required, for: .horizontal)
        remove.identifier = NSUserInterfaceItemIdentifier(bundleID)

        let s = NSStackView(views: [iconView, name, remove])
        s.orientation = .horizontal
        s.spacing = 10
        s.alignment = .centerY
        s.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            s.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            s.topAnchor.constraint(equalTo: cell.topAnchor, constant: 8),
            s.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -8)
        ])
        return cell
    }

    private func appName(_ bundleID: String) -> String {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let n = app.localizedName { return n }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    @objc private func addPinnedApp() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = Lang.t("고정할 앱 선택", "Choose apps to pin")
        if #available(macOS 11.0, *) { panel.allowedContentTypes = [.application] }
        // PWA(Chrome Apps.localized / Brave Browser Apps)도 여기 하위에 있어 접근 쉽게 ~/Applications 기본
        let userApps = NSHomeDirectory() + "/Applications"
        panel.directoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: userApps) ? userApps : "/Applications")
        if panel.runModal() == .OK {
            for url in panel.urls {
                if let b = Bundle(url: url), let id = b.bundleIdentifier { Settings.shared.addPin(id) }
            }
            onSettingsChanged?()
            selectPane(tabPinned)   // 목록 새로고침
        }
    }

    // 실행 중인 앱(켜둔 PWA 포함) 목록을 팝업으로 → 클릭 시 고정
    @objc private func showRunningApps(_ sender: NSButton) {
        let myBundle = Bundle.main.bundleIdentifier ?? ""
        let pinned = Set(Settings.shared.pinnedAppList)
        var seen = Set<String>()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .compactMap { app -> NSRunningApplication? in
                guard let id = app.bundleIdentifier, id != myBundle, !pinned.contains(id) else { return nil }
                return seen.insert(id).inserted ? app : nil
            }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }

        let menu = NSMenu()
        if apps.isEmpty {
            let it = NSMenuItem(title: Lang.t("추가할 실행 중 앱이 없습니다", "No running apps to add"), action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it)
        }
        for app in apps {
            guard let id = app.bundleIdentifier else { continue }
            let it = NSMenuItem(title: app.localizedName ?? id, action: #selector(pinRunning(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = id
            if let icon = app.icon { icon.size = NSSize(width: 16, height: 16); it.image = icon }
            menu.addItem(it)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func pinRunning(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Settings.shared.addPin(id)
        onSettingsChanged?()
        selectPane(tabPinned)
    }

    @objc private func removePinned(_ s: NSButton) {
        guard let id = s.identifier?.rawValue else { return }
        Settings.shared.removePin(id)
        onSettingsChanged?()
        selectPane(tabPinned)
    }

    // MARK: - 일반 탭

    private func buildGeneralPane() -> NSView {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let title = NSTextField(labelWithString: "IndexTab")
        title.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        let ver = NSTextField(labelWithString: "\(Lang.t("버전", "Version")) \(version)")
        ver.textColor = .secondaryLabelColor

        let logBtn = NSButton(title: Lang.t("진단 로그 열기", "Open Diagnostic Log"), target: self, action: #selector(openLog))
        logBtn.bezelStyle = .rounded

        let note = NSTextField(labelWithString: Lang.t(
            "사이드 탭·런처 목록은 앱 이름(철자) 오름차순으로 정렬됩니다.",
            "Side tabs and the launcher list are sorted alphabetically by app name."))
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 540

        let spacer = NSView()
        spacer.heightAnchor.constraint(equalToConstant: 8).isActive = true

        // 모니터 경계 멈칫
        let edgeTitle = NSTextField(labelWithString: Lang.t("모니터 경계 멈칫", "Edge hold between monitors"))
        edgeTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let edgePop = NSPopUpButton(frame: .zero, pullsDown: false)
        for v in EdgeBump.holdOptions {
            edgePop.addItem(withTitle: v == 0 ? Lang.t("끔", "Off") : String(format: Lang.t("%.1f초", "%.1fs"), v))
        }
        let cur = Settings.shared.edgeHold
        edgePop.selectItem(at: EdgeBump.holdOptions.firstIndex(where: { abs($0 - cur) < 0.001 }) ?? 2)
        edgePop.target = self
        edgePop.action = #selector(edgeHoldChanged(_:))
        let tabsOnly = NSButton(checkboxWithTitle: Lang.t("탭이 있는 가장자리에서만 (권장)", "Only at edges with tabs (recommended)"),
                                target: self, action: #selector(edgeTabsOnlyChanged(_:)))
        tabsOnly.state = Settings.shared.edgeHoldTabsOnly ? .on : .off
        let edgeRow = NSStackView(views: [edgePop, tabsOnly])
        edgeRow.orientation = .horizontal
        edgeRow.spacing = 14
        let edgeNote = NSTextField(labelWithString: Lang.t(
            "커서가 옆 모니터로 넘어가려 할 때 가장자리에 잠깐 붙잡아, 이음새에 붙은 탭을 쉽게 고를 수 있어요. 계속 밀면 넘어가요.\nCursorLens에도 같은 기능이 있어요. 둘 다 켜면 멈칫이 두 번 겹칠 수 있어 한쪽만 켜는 걸 권해요.",
            "Briefly holds the cursor at the edge before crossing to the next monitor so tabs on the seam are easy to hit. Keep pushing to cross."))
        edgeNote.textColor = .secondaryLabelColor
        edgeNote.lineBreakMode = .byWordWrapping
        edgeNote.preferredMaxLayoutWidth = 540

        let spacer2 = NSView()
        spacer2.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let stack = vStack([title, ver, spacer, edgeTitle, edgeRow, edgeNote, spacer2, logBtn, note], spacing: 12)
        return stack
    }

    @objc private func edgeHoldChanged(_ s: NSPopUpButton) {
        let v = EdgeBump.holdOptions[max(0, s.indexOfSelectedItem)]
        Settings.shared.edgeHold = v
        Log.tracker("EDGEHOLD 시간=\(v)")
    }

    @objc private func edgeTabsOnlyChanged(_ s: NSButton) {
        Settings.shared.edgeHoldTabsOnly = (s.state == .on)
        Log.tracker("EDGEHOLD 탭에서만=\(s.state == .on)")
    }

    @objc private func openLog() { onOpenLog?() }
}

// 스크롤 문서용 flipped 뷰 — 내용이 위에서부터 아래로 쌓이게
final class FlippedDocView: NSView {
    override var isFlipped: Bool { true }
}

// 다크/라이트 외형 변화에 배경·테두리를 다시 칠하는 카드
// (layer.backgroundColor에 .cgColor를 한 번 구우면 모드 전환에 안 따라오므로 updateLayer로 갱신)
final class CardView: NSView {
    var fill: NSColor = .controlBackgroundColor { didSet { needsDisplay = true } }
    var stroke: NSColor = .separatorColor { didSet { needsDisplay = true } }
    var strokeWidth: CGFloat = 1
    var radius: CGFloat = 8

    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let apply = {
            self.layer?.backgroundColor = self.fill.cgColor
            self.layer?.borderColor = self.stroke.cgColor
        }
        if #available(macOS 11.0, *) {
            effectiveAppearance.performAsCurrentDrawingAppearance(apply)
        } else {
            let prev = NSAppearance.current
            NSAppearance.current = effectiveAppearance
            apply()
            NSAppearance.current = prev
        }
        layer?.borderWidth = strokeWidth
        layer?.cornerRadius = radius
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true   // 모드 바뀌면 다시 칠함
    }
}
