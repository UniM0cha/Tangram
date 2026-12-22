// Tangram — 단축키로 창을 반쪽·1/4·채우기·다른 모니터로, 두 창 사이 중간 바로 크기 조절.
// 테스트: Tangram --do left|right|up|down|fill|restore|center|prev|next [--app 앱이름]   /  Tangram --pair  /  Tangram --drag 60 [--seam 1]  /  Tangram --cross 80,-60
import AppKit
import ServiceManagement

func run(_ a: Action) {
    let t = Tiler.shared
    switch a {
    case .left: t.snap(.left)
    case .right: t.snap(.right)
    case .up: t.snap(.up)
    case .down: t.snap(.down)
    case .fill: t.fill()
    case .restore: t.restore()
    case .center: t.center()
    case .prevDisplay: t.moveDisplay(-1)
    case .nextDisplay: t.moveDisplay(1)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var item: NSStatusItem!
    private lazy var normalIcon: NSImage = tangramIcon()
    private lazy var warnIcon: NSImage? = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Tangram")
    private var lastWarn: Bool?
    private var trustTimer: Timer?
    lazy var settings: SettingsWindow = {
        let s = SettingsWindow()
        s.onShortcutsChanged = { HotKeys.registerAll(run) }
        return s
    }()

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = normalIcon
        let menu = NSMenu(); menu.delegate = self; item.menu = menu
        HotKeys.registerAll(run)
        Divider.shared.start()
        watchRivals()
        Updater.shared.start()
        Tiler.shared.startDragRestore()
        if !AXIsProcessTrusted() {
            // 처음 실행: 권한 목록에 Tangram 을 올리고 설정 창을 띄움. 권한이 켜질 때까지만 3초마다 확인한다.
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            settings.show()
            ensureTrustTimer()
        }
        if Prefs.store.object(forKey: "loginSet") == nil {   // 처음 한 번은 로그인 시 실행 켜 둠
            Prefs.store.set(true, forKey: "loginSet")
            try? SMAppService.mainApp.register()
        }
    }

    private func ensureTrustTimer() {
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.updateIcon() }
    }

    // 같은 단축키를 쥐는 창 관리 앱이 켜져 있으면 키가 Tangram 까지 안 옴 → 알려 주고 종료 버튼 제공
    static let rivals: [String: String] = [
        "com.knollsoft.Rectangle": "Rectangle", "com.knollsoft.Hookshot": "Rectangle Pro",
        "com.crowdcafe.windowmagnet": "Magnet", "com.divisiblebyzero.Spectacle": "Spectacle",
    ]
    var runningRivals: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { AppDelegate.rivals[$0.bundleIdentifier ?? ""] != nil }
    }
    func watchRivals() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let ra = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      AppDelegate.rivals[ra.bundleIdentifier ?? ""] != nil else { return }
                // 다른 앱이 꺼지면 단축키를 다시 등록해서 확실히 가져옴
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { HotKeys.registerAll(run); self?.updateIcon() }
            }
        }
        updateIcon()
    }
    func updateIcon() {
        let trusted = AXIsProcessTrusted()
        if trusted {
            trustTimer?.invalidate()
            trustTimer = nil
        } else {
            ensureTrustTimer()
        }
        let warn = !runningRivals.isEmpty || !trusted
        guard warn != lastWarn else { return }
        lastWarn = warn
        item.button?.image = warn ? warnIcon : normalIcon
    }
    @objc func quitRivals() { runningRivals.forEach { $0.terminate() } }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { settings.show(); return false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateIcon()
        menu.removeAllItems()
        let head = NSMenuItem(title: AXIsProcessTrusted() ? "Tangram" : "Tangram — 손쉬운 사용 권한 필요", action: nil, keyEquivalent: "")
        menu.addItem(head)
        for r in runningRivals {
            let name = AppDelegate.rivals[r.bundleIdentifier ?? ""] ?? "다른 앱"
            let w = NSMenuItem(title: "⚠️ \(name) 이(가) 켜져 있어서 단축키가 겹침 — 눌러서 종료", action: #selector(quitRivals), keyEquivalent: "")
            w.target = self; menu.addItem(w)
        }
        if !AXIsProcessTrusted() {
            let w = NSMenuItem(title: "⚠️ 손쉬운 사용 권한 켜기…", action: #selector(openSettings), keyEquivalent: ""); w.target = self; menu.addItem(w)
        }
        menu.addItem(.separator())

        // 속도: 스프링 시간
        let title = NSMenuItem(title: "속도", action: nil, keyEquivalent: ""); title.isEnabled = false
        menu.addItem(title)
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 28))
        speedSlider.frame = NSRect(x: 18, y: 4, width: 170, height: 20)
        speedSlider.minValue = 0; speedSlider.maxValue = 400; speedSlider.isContinuous = true
        speedSlider.doubleValue = Prefs.animMs; speedSlider.target = self; speedSlider.action = #selector(speedMoved)
        speedLabel.frame = NSRect(x: 190, y: 6, width: 52, height: 16)
        speedLabel.alignment = .right; speedLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        speedLabel.stringValue = AppDelegate.msText(Prefs.animMs)
        row.addSubview(speedSlider); row.addSubview(speedLabel)
        let rowItem = NSMenuItem(); rowItem.view = row; menu.addItem(rowItem)
        for (name, ms) in [("즉시", 0.0), ("빠르게 0.15초", 150.0), ("기본 0.24초", Prefs.defaultMs), ("느리게 0.35초", 350.0)] {
            let it = NSMenuItem(title: name, action: #selector(speedPreset(_:)), keyEquivalent: "")
            it.target = self; it.tag = Int(ms); it.state = Int(Prefs.animMs) == Int(ms) ? .on : .off
            it.indentationLevel = 1
            menu.addItem(it)
        }
        menu.addItem(.separator())

        let blue = NSMenuItem(title: "파란 테두리로 옮기기", action: #selector(toggleOutline), keyEquivalent: "")
        blue.target = self; blue.state = Prefs.liveMove ? .off : .on; menu.addItem(blue)
        let dr = NSMenuItem(title: "끌어서 옮기면 원래 크기로", action: #selector(toggleDragRestore), keyEquivalent: "")
        dr.target = self; dr.state = Prefs.restoreOnDrag ? .on : .off; menu.addItem(dr)
        let div = NSMenuItem(title: "중간 바", action: #selector(toggleDivider), keyEquivalent: "")
        div.target = self; div.state = Prefs.divider ? .on : .off; menu.addItem(div)
        menu.addItem(.separator())
        let up = NSMenuItem(title: Updater.shared.menuTitle, action: #selector(updateNow), keyEquivalent: "")
        up.target = self; up.isEnabled = Updater.shared.menuEnabled; menu.addItem(up)
        let au = NSMenuItem(title: "자동으로 업데이트 확인", action: #selector(toggleAutoUpdate), keyEquivalent: "")
        au.target = self; au.state = Updater.auto ? .on : .off; menu.addItem(au)
        let tr = NSMenuItem(title: "움직임 기록 (문제 확인용)", action: #selector(toggleTrace), keyEquivalent: "")
        tr.target = self; tr.state = Tracer.enabled ? .on : .off; menu.addItem(tr)
        menu.addItem(.separator())
        let s = NSMenuItem(title: "설정… (단축키)", action: #selector(openSettings), keyEquivalent: ","); s.target = self; menu.addItem(s)
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    let speedSlider = NSSlider()
    let speedLabel = NSTextField(labelWithString: "")
    static func msText(_ ms: Double) -> String { ms == 0 ? "즉시" : String(format: "%.2f초", ms / 1000) }
    @objc func speedMoved() {
        Prefs.animMs = (speedSlider.doubleValue / 10).rounded() * 10
        speedLabel.stringValue = AppDelegate.msText(Prefs.animMs)
    }
    @objc func speedPreset(_ i: NSMenuItem) { Prefs.animMs = Double(i.tag) }
    @objc func toggleOutline() { Prefs.liveMove.toggle() }
    @objc func toggleDragRestore() { Prefs.restoreOnDrag.toggle() }
    @objc func updateNow() { Updater.shared.menuAction() }   // 새 버전이 있으면 안내 창, 아니면 바로 확인
    @objc func toggleAutoUpdate() { Updater.auto.toggle() }
    @objc func toggleTrace() {
        Tracer.enabled.toggle()
        if Tracer.enabled { Tracer.append("## 기록 시작 \(Date()) Tangram \(Updater.shared.current)\n") }
    }
    @objc func toggleDivider() { Prefs.divider.toggle(); Divider.shared.scan(force: true) }
    @objc func openSettings() { settings.show() }
}

// MARK: 시작
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

let app = NSApplication.shared
if let what = arg("--do") {
    // 테스트 모드: 한 번 실행하고 끝
    app.setActivationPolicy(.prohibited)
    Tiler.shared.testApp = arg("--app")
    let map: [String: Action] = ["left": .left, "right": .right, "up": .up, "down": .down, "fill": .fill,
                                 "restore": .restore, "center": .center, "prev": .prevDisplay, "next": .nextDisplay]
    let t0 = Date()
    for w in what.split(separator: ",") {   // 여러 개: left,down,restore
        guard let a = map[String(w)] else { print("unknown \(w)"); exit(1) }
        run(a)
        RunLoop.current.run(until: Date().addingTimeInterval(Double(arg("--wait") ?? "0.8") ?? 0.8))
        if let t = AX.focused(testApp: arg("--app")), let f = AX.frame(t.win) { print("\(w): \(f)") }
    }
    if let t = AX.focused(testApp: arg("--app")), let f = AX.frame(t.win) { print("frame \(f)  (\(Int(Date().timeIntervalSince(t0) * 1000))ms)") }
    exit(0)
}
if let dx = arg("--drag").flatMap(Double.init) {
    app.setActivationPolicy(.prohibited)
    Divider.shared.start()
    Divider.shared.testDrag(CGFloat(dx), seam: arg("--seam").flatMap { Int($0) } ?? 0)
    exit(0)
}
if let d = arg("--cross")?.split(separator: ",").compactMap({ Double($0) }), d.count == 2 {
    app.setActivationPolicy(.prohibited)
    Divider.shared.start()
    Divider.shared.testCross(CGFloat(d[0]), CGFloat(d[1]))
    exit(0)
}
if args.contains("--pair") {
    let (seams, crosses) = Divider.findAll()
    if seams.isEmpty { print("no pair") }
    for c in crosses { print("cross x=\(c.x) y=\(c.y) gap=\(c.gapX),\(c.gapY) w=\(c.w.map { Geo.short($0.frame) })") }
    for (i, p) in seams.enumerated() {
        print("pair \(i) vertical=\(p.vertical) seam=\(p.seam) gap=\(p.gap) span=\(p.span) a=\(p.firsts.map { Geo.short($0.frame) }) b=\(p.seconds.map { Geo.short($0.frame) })")
    }
    exit(0)
}
Updater.finishIfRelaunched(args)
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()


/// 메뉴 막대 아이콘: 앱 아이콘처럼 왼쪽 큰 칸 + 오른쪽 위(진하게)·아래(흐리게) 칸 + 두 칸 사이 손잡이 막대(중간 바)
func tangramIcon() -> NSImage {
    let W: CGFloat = 21, H: CGFloat = 18
    let img = NSImage(size: NSSize(width: W, height: H), flipped: false) { _ in
        let y0: CGFloat = 1.5, top = H - 1.5, gap: CGFloat = 2.4, lw: CGFloat = 8.6, rad: CGFloat = 2.2
        NSColor.black.set()
        NSBezierPath(roundedRect: NSRect(x: 0.5, y: y0, width: lw, height: top - y0), xRadius: rad, yRadius: rad).fill()
        let rx = 0.5 + lw + gap, rw = W - 0.5 - rx, hh = (top - y0 - gap) / 2
        NSBezierPath(roundedRect: NSRect(x: rx, y: y0 + hh + gap, width: rw, height: hh), xRadius: rad, yRadius: rad).fill()
        NSColor.black.withAlphaComponent(0.4).set()
        NSBezierPath(roundedRect: NSRect(x: rx, y: y0, width: rw, height: hh), xRadius: rad, yRadius: rad).fill()
        NSColor.black.set()
        NSBezierPath(roundedRect: NSRect(x: 0.5 + lw + gap / 2 - 0.6, y: H / 2 - 3, width: 1.2, height: 6), xRadius: 0.6, yRadius: 0.6).fill()
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Tangram"
    return img
}
