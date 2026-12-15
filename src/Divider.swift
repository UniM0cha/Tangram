// 중간 바: 한 화면에서 맨 앞 두 창이 좌우(또는 위아래)로 맞닿아 있으면, 경계에 마우스를 잠깐 올렸을 때 바가 나타남.
// 바를 끌면 두 창 크기가 같이 바뀜. 평소엔 마우스를 통과시켜서 스크롤바·창 가장자리를 가리지 않음.
import AppKit
import QuartzCore

final class Divider: NSObject {
    static let shared = Divider()

    struct Win { let pid: pid_t; let frame: CGRect; var z = 0 }
    struct Pair {
        let first: Win, second: Win   // 왼쪽/위 창, 오른쪽/아래 창
        let vertical: Bool            // true: 세로 경계(좌우 배치)
        var seam: CGFloat             // 경계 중심 좌표 (AX)
        let gap: CGFloat
        let span: ClosedRange<CGFloat> // 경계가 걸친 구간 (vertical 이면 y 범위)
        var hit: CGRect {             // 마우스를 올리면 반응하는 영역 (AX)
            vertical ? CGRect(x: seam - 5, y: span.lowerBound, width: 10, height: span.upperBound - span.lowerBound)
                     : CGRect(x: span.lowerBound, y: seam - 5, width: span.upperBound - span.lowerBound, height: 10)
        }
    }

    private var panel: NSPanel!
    private var bar: BarView!
    private var timer: Timer?
    private var pair: Pair?
    private var shown = false
    private var hoverWork: DispatchWorkItem?
    private var monitors: [Any] = []

    // 끄는 중 상태
    private var drag: (a: AXUIElement, b: AXUIElement, appA: AXUIElement, appB: AXUIElement, enhA: Bool, enhB: Bool,
                       startMouse: CGPoint, startSeam: CGFloat, fa: CGRect, fb: CGRect)?
    private var lastApplied: CGFloat = .nan
    // 앱 창에 크기를 쓰는 일은 메인 스레드 밖(axQ)에서. 예전엔 마우스가 움직일 때마다 메인에서 크기·위치를 3~4번 쓰고 기다려서
    // (느린 앱은 한 번에 20ms 넘음) 바와 커서까지 같이 버벅였음. 지금: 바는 마우스를 바로 따라가고,
    // 창은 뒤에서 '마지막 위치만' 따라감 (쓰는 동안 밀린 위치는 건너뜀)
    private let axQ = DispatchQueue(label: "tangram.divider", qos: .userInteractive)
    private let pendLock = NSLock()
    private var pendingEdge: CGFloat?          // 다음에 쓸 경계 (pendLock)
    private var writing = false                // axQ 가 쓰는 중 (pendLock)
    private var workerLast: CGFloat = .nan     // axQ 전용: 마지막으로 쓴 경계
    // 끄는 중 알게 된 창의 최소 크기 (pendLock). 음악처럼 최소 높이가 큰 앱은 그보다 더 끌면 창이 화면 밖으로 밀렸다 돌아오고
    // 바도 창 위로 넘어가며 깜빡였음 → 한 번 걸리면 기억해 두고 바와 경계를 거기서 멈춤
    private var minA: CGFloat = 0, minB: CGFloat = 0

    static let thickness: CGFloat = 26   // 패널 폭 (잡기 쉬운 영역)
    static let minSize: CGFloat = 240    // 창이 이보다 작아지지 않게

    func start() {
        panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .floating; panel.ignoresMouseEvents = true; panel.alphaValue = 0
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        panel.becomesKeyOnlyIfNeeded = true
        bar = BarView(frame: panel.contentView!.bounds)
        bar.autoresizingMask = [.width, .height]
        bar.owner = self
        panel.contentView!.addSubview(bar)

        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.scan() }
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in self?.mouseMoved() } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] e in self?.mouseMoved(); return e } as Any)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.hide(); self?.pair = nil
        }
    }

    // MARK: 짝 찾기

    func scan() {
        guard drag == nil else { return }
        guard Prefs.divider, AXIsProcessTrusted() else { pair = nil; hide(); return }
        let found = Divider.findPair()
        if let p = found, let old = pair, p.vertical == old.vertical, abs(p.seam - old.seam) < 1,
           p.first.frame == old.first.frame, p.second.frame == old.second.frame { return }
        pair = found
        if pair == nil { hide() } else if shown { place(); if !pair!.hit.insetBy(dx: -14, dy: -14).contains(Geo.mouseAX()) { hide() } }
    }

    static func findPair() -> Pair? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let me = getpid()
        var wins: [Win] = []      // 짝 후보: 일반 창, 앞 → 뒤 순서
        var cover: [Win] = []     // 가림 검사용: 크기 상관없이 일반·떠 있는 창 전부
        for (z, d) in list.enumerated() {
            guard let layer = d[kCGWindowLayer as String] as? Int, layer < 20,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd), r.width > 1, r.height > 1 else { continue }
            let w = Win(pid: pid, frame: r, z: z)
            cover.append(w)
            if layer == 0, r.width >= 160, r.height >= 160 { wins.append(w) }
        }
        // 마우스가 있는 화면부터
        let mouse = Geo.mouseAX()
        let screens = NSScreen.screens.sorted { a, _ in Geo.toAX(a.frame).contains(mouse) }
        for s in screens {
            let vf = Geo.visible(s)
            let on = wins.filter { vf.insetBy(dx: -4, dy: -4).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            guard on.count >= 2 else { continue }
            // 전체 화면·Split View(메뉴 막대까지 덮는 창)에서는 시스템 경계가 따로 있으니 안 띄움
            let full = Geo.toAX(s.frame)
            if on[0].frame.height >= full.height - 1 || on[1].frame.height >= full.height - 1 { continue }
            guard let p = pairOf(on[0], on[1]) else { continue }
            // 두 창보다 앞에 있는 다른 창(작은 창, 다른 화면에 걸친 창 포함)이 경계를 가리면 안 띄움
            let back = max(on[0].z, on[1].z)
            if cover.contains(where: { $0.z < back && $0.z != on[0].z && $0.z != on[1].z && $0.frame.intersects(p.hit.insetBy(dx: -4, dy: -4)) }) { continue }
            return p
        }
        return nil
    }

    static func pairOf(_ a: Win, _ b: Win) -> Pair? {
        let tol: CGFloat = 16
        // 좌우
        do {
            let (l, r) = a.frame.minX <= b.frame.minX ? (a, b) : (b, a)
            let gap = r.frame.minX - l.frame.maxX
            let lo = max(l.frame.minY, r.frame.minY), hi = min(l.frame.maxY, r.frame.maxY)
            if gap >= -2, gap <= tol, hi - lo >= 0.6 * min(l.frame.height, r.frame.height) {
                return Pair(first: l, second: r, vertical: true, seam: l.frame.maxX + gap / 2, gap: gap, span: lo...hi)
            }
        }
        // 위아래
        do {
            let (t, btm) = a.frame.minY <= b.frame.minY ? (a, b) : (b, a)
            let gap = btm.frame.minY - t.frame.maxY
            let lo = max(t.frame.minX, btm.frame.minX), hi = min(t.frame.maxX, btm.frame.maxX)
            if gap >= -2, gap <= tol, hi - lo >= 0.6 * min(t.frame.width, btm.frame.width) {
                return Pair(first: t, second: btm, vertical: false, seam: t.frame.maxY + gap / 2, gap: gap, span: lo...hi)
            }
        }
        return nil
    }

    // MARK: 보이기 / 숨기기

    private func mouseMoved() {
        guard drag == nil, let p = pair else { return }
        let m = Geo.mouseAX()
        if shown {
            if !p.hit.insetBy(dx: -14, dy: -14).contains(m) { hide() }
            return
        }
        if p.hit.contains(m), NSEvent.pressedMouseButtons == 0 {
            // 잠깐 머물러야 나타남 (다른 앱에서 끄는 중이면 안 뜸) (지나가기만 하면 안 뜸)
            if hoverWork == nil {
                let w = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.hoverWork = nil
                    if let p = self.pair, NSEvent.pressedMouseButtons == 0, p.hit.insetBy(dx: -2, dy: -2).contains(Geo.mouseAX()) { self.show() }
                }
                hoverWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: w)
            }
        } else { hoverWork?.cancel(); hoverWork = nil }
    }

    private func place() {
        guard let p = pair else { return }
        let t = Divider.thickness
        let r = p.vertical
            ? CGRect(x: p.seam - t / 2, y: p.span.lowerBound, width: t, height: p.span.upperBound - p.span.lowerBound)
            : CGRect(x: p.span.lowerBound, y: p.seam - t / 2, width: p.span.upperBound - p.span.lowerBound, height: t)
        panel.setFrame(Geo.toCocoa(r), display: true)
        bar.vertical = p.vertical
    }

    private func show() {
        guard pair != nil else { return }
        place()
        shown = true
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        bar.setState(.hover)
        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.15; panel.animator().alphaValue = 1 }
        NSCursor.resizeFor(vertical: bar.vertical).set()
    }

    func hide() {
        hoverWork?.cancel(); hoverWork = nil
        guard shown, drag == nil else { return }
        shown = false
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.18; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in if self?.shown == false { self?.panel.orderOut(nil) } })
        NSCursor.arrow.set()
    }

    // MARK: 끌기

    func beginDrag(at start: CGPoint? = nil) {
        guard let p = pair,
              let a = AX.window(pid: p.first.pid, matching: p.first.frame),
              let b = AX.window(pid: p.second.pid, matching: p.second.frame),
              Divider.resizable(a), Divider.resizable(b) else { NSSound.beep(); return }
        let appA = AXUIElementCreateApplication(p.first.pid), appB = AXUIElementCreateApplication(p.second.pid)
        let enhA = AX.attr(appA, "AXEnhancedUserInterface") as? Bool ?? false
        let enhB = AX.attr(appB, "AXEnhancedUserInterface") as? Bool ?? false
        if enhA { AXUIElementSetAttributeValue(appA, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        if enhB { AXUIElementSetAttributeValue(appB, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        drag = (a, b, appA, appB, enhA, enhB, start ?? Geo.mouseAX(), p.seam, p.first.frame, p.second.frame)
        lastApplied = p.vertical ? p.first.frame.maxX : p.first.frame.maxY
        axQ.sync { workerLast = lastApplied }
        pendLock.lock(); minA = 0; minB = 0; pendLock.unlock()
        bar.setState(.dragging)
    }

    static func resizable(_ w: AXUIElement) -> Bool {
        var ok = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &ok) == .success && ok.boolValue
    }

    func dragged(to point: CGPoint? = nil) {
        guard let d = drag, var p = pair else { return }
        let m = point ?? Geo.mouseAX()
        let delta = p.vertical ? m.x - d.startMouse.x : m.y - d.startMouse.y
        // 정수 좌표로: 앞 창의 끝(edge)을 옮기고, 뒤 창은 원래 간격(gap)만큼 떨어뜨림
        let gap = (p.vertical ? d.fb.minX - d.fa.maxX : d.fb.minY - d.fa.maxY).rounded()
        let startEdge = p.vertical ? d.fa.maxX : d.fa.maxY
        pendLock.lock(); let mA = minA, mB = minB; pendLock.unlock()
        let lo = (p.vertical ? d.fa.minX : d.fa.minY) + max(Divider.minSize, mA)
        let hi = (p.vertical ? d.fb.maxX : d.fb.maxY) - max(Divider.minSize, mB) - gap
        guard lo < hi else { return }
        let edge = min(max(startEdge + delta, lo), hi).rounded()
        guard edge != lastApplied else { return }
        lastApplied = edge
        p.seam = edge + gap / 2; pair = p
        place()                                   // 바는 바로 따라감
        submit(edge)
    }

    /// 창에 쓸 경계를 넘김. 쓰는 중이면 마지막 값만 남겨 두고, 끝나면 그걸 씀
    private func submit(_ edge: CGFloat) {
        pendLock.lock(); pendingEdge = edge
        let start = !writing; if start { writing = true }
        pendLock.unlock()
        guard start, let d = drag, let p = pair else { return }
        let v = p.vertical
        axQ.async { [weak self] in
            guard let self else { return }
            while true {
                self.pendLock.lock()
                guard let e = self.pendingEdge else { self.writing = false; self.pendLock.unlock(); return }
                self.pendingEdge = nil
                self.pendLock.unlock()
                let (real, mA, mB) = Divider.apply(edge: e, last: self.workerLast, d: d, vertical: v)
                self.workerLast = real
                if mA > 0 || mB > 0 {
                    self.pendLock.lock()
                    if mA > 0 { self.minA = max(self.minA, mA) }
                    if mB > 0 { self.minB = max(self.minB, mB) }
                    self.pendLock.unlock()
                }
                if real != e {                        // 최소 크기 때문에 덜 움직였으면 바도 맞춤
                    DispatchQueue.main.async {
                        guard var q = self.pair, self.drag != nil else { return }
                        let gap = (v ? d.fb.minX - d.fa.maxX : d.fb.minY - d.fa.maxY).rounded()
                        q.seam = real + gap / 2; self.pair = q; self.place()
                    }
                }
            }
        }
    }

    /// 두 창에 경계를 씀 (axQ).
    /// 크롬·음악처럼 크기가 바뀔 때 다시 그리는 데 오래 걸리는 앱은, 쓸 때마다 그 앱이 끝낼 때까지 기다려야 해서
    /// 두 창을 차례로 쓰면 (앞 창 + 뒤 창 + 다시 읽기) 시간이 다 더해져 버벅였음.
    /// → 두 창은 서로 다른 앱이니 동시에 씀 (qa, qb). 다 쓴 뒤 줄어든 창이 작아졌을 때(1200pt 아래)만 다시 읽어서 최소 크기에 걸렸는지 확인
    private static let qa = DispatchQueue(label: "tangram.divider.a", qos: .userInteractive)
    private static let qb = DispatchQueue(label: "tangram.divider.b", qos: .userInteractive)
    private static let checkBelow: CGFloat = 1200   // 이보다 작아진 창만 최소 크기에 걸렸는지 확인
    private static func apply(edge: CGFloat, last: CGFloat,
                              d: (a: AXUIElement, b: AXUIElement, appA: AXUIElement, appB: AXUIElement, enhA: Bool, enhB: Bool,
                                  startMouse: CGPoint, startSeam: CGFloat, fa: CGRect, fb: CGRect), vertical v: Bool) -> (CGFloat, CGFloat, CGFloat) {
        let gap = (v ? d.fb.minX - d.fa.maxX : d.fb.minY - d.fa.maxY).rounded()
        func len(_ r: CGRect) -> CGFloat { v ? r.width : r.height }
        func sized(_ r: CGRect, _ l: CGFloat) -> CGSize { v ? CGSize(width: l, height: r.height) : CGSize(width: r.width, height: l) }
        func at(_ r: CGRect, _ o: CGFloat) -> CGPoint { v ? CGPoint(x: o, y: r.minY) : CGPoint(x: r.minX, y: o) }
        let aStart = v ? d.fa.minX : d.fa.minY, bEnd = v ? d.fb.maxX : d.fb.maxY
        let base = last.isNaN ? (v ? d.fa.maxX : d.fa.maxY) : last
        let growA = edge > base
        let la = edge - aStart, lb = bEnd - edge - gap
        // 두 창 동시에
        // 뒤 창을 줄일 땐 크기를 먼저 쓰고, 작아진 창이면 실제 크기를 다시 읽어서 그 크기로 아래(오른쪽) 끝에 붙임.
        // 예전엔 최소 크기에 걸려 덜 줄었는데도 원하는 자리로 옮겨서, 창 끝이 화면 밖으로 밀렸다가 다시 돌아왔음
        var bl: CGFloat?
        let g = DispatchGroup()
        g.enter(); qa.async { AX.setSize(d.a, sized(d.fa, la)); g.leave() }
        g.enter(); qb.async {
            if growA {
                AX.setSize(d.b, sized(d.fb, lb))
                if lb < checkBelow, let r = AX.frame(d.b).map(len), r - lb >= 1 { bl = r }
                AX.setPos(d.b, at(d.fb, bEnd - (bl ?? lb)))
            } else { AX.setPos(d.b, at(d.fb, edge + gap)); AX.setSize(d.b, sized(d.fb, lb)) }   // 뒤 창 커짐: 위치 먼저
            g.leave()
        }
        g.wait()
        // 뒤 창이 최소 크기에 걸렸으면 앞 창을 거기에 맞춤
        if let bl {
            let real = bEnd - bl - gap
            AX.setSize(d.a, sized(d.fa, real - aStart))
            return (real, 0, bl)
        }
        // 앞 창이 최소 크기에 걸렸으면 뒤 창을 거기에 맞춤
        if !growA, la < checkBelow, let al = AX.frame(d.a).map(len), al - la >= 1 {
            let real = aStart + al
            AX.setPos(d.b, at(d.fb, real + gap)); AX.setSize(d.b, sized(d.fb, bEnd - real - gap))
            return (real, al, 0)
        }
        return (edge, 0, 0)
    }

    /// 테스트: 경계를 dx 만큼 끌기
    func testDrag(_ dx: CGFloat) {
        pair = Divider.findPair()
        guard let p = pair else { print("no pair"); return }
        let s = p.vertical ? CGPoint(x: p.seam, y: 0) : CGPoint(x: 0, y: p.seam)
        beginDrag(at: s)
        for i in 1...20 {
            let k = dx * CGFloat(i) / 20
            dragged(to: p.vertical ? CGPoint(x: s.x + k, y: 0) : CGPoint(x: 0, y: s.y + k))
        }
        drag.map { d in print("a \(AX.frame(d.a)!)  b \(AX.frame(d.b)!)") }
        endDrag()
    }

    func endDrag() {
        guard let d = drag else { return }
        axQ.sync {}                                   // 뒤에서 쓰던 마지막 위치까지 다 쓴 뒤에 끝냄
        workerLast = .nan
        if d.enhA { AXUIElementSetAttributeValue(d.appA, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        if d.enhB { AXUIElementSetAttributeValue(d.appB, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        drag = nil
        bar.setState(.hover)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.pair = nil; self?.scan()
            if let self, let p = self.pair, !p.hit.insetBy(dx: -14, dy: -14).contains(Geo.mouseAX()) { self.hide() }
            if self?.pair == nil { self?.hide() }
        }
    }
}

extension NSCursor {
    static func resizeFor(vertical: Bool) -> NSCursor { vertical ? .resizeLeftRight : .resizeUpDown }
}

/// 바 모양: 경계를 따라 얇은 반투명 줄 + 가운데 손잡이
final class BarView: NSView {
    enum State { case hover, dragging }
    weak var owner: Divider?
    var vertical = true { didSet { needsLayout = true } }
    private let line = CALayer(), grip = CALayer()
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(line); layer?.addSublayer(grip)
        line.cornerRadius = 3
        grip.cornerRadius = 2.5
        line.shadowOpacity = 0.25; line.shadowRadius = 4; line.shadowOffset = .zero
    }
    required init?(coder: NSCoder) { fatalError() }

    func setState(_ s: State) {
        CATransaction.begin(); CATransaction.setAnimationDuration(0.15)
        let accent = NSColor.controlAccentColor
        switch s {
        case .hover:
            line.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.92).cgColor
            line.borderColor = NSColor.separatorColor.cgColor; line.borderWidth = 0.5
            grip.backgroundColor = NSColor.secondaryLabelColor.cgColor
        case .dragging:
            line.backgroundColor = accent.withAlphaComponent(0.9).cgColor
            line.borderWidth = 0
            grip.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        }
        CATransaction.commit()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let b = bounds, w: CGFloat = 6, gl: CGFloat = min(56, (vertical ? b.height : b.width) * 0.3)
        if vertical {
            line.frame = CGRect(x: b.midX - w / 2, y: 0, width: w, height: b.height)
            grip.frame = CGRect(x: b.midX - 2.5, y: b.midY - gl / 2, width: 5, height: gl)
        } else {
            line.frame = CGRect(x: 0, y: b.midY - w / 2, width: b.width, height: w)
            grip.frame = CGRect(x: b.midX - gl / 2, y: b.midY - 2.5, width: gl, height: 5)
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        if let a = area { removeTrackingArea(a) }
        area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .inVisibleRect], owner: self)
        addTrackingArea(area!)
    }
    override func cursorUpdate(with e: NSEvent) { NSCursor.resizeFor(vertical: vertical).set() }
    override func mouseMoved(with e: NSEvent) { NSCursor.resizeFor(vertical: vertical).set() }
    override func mouseEntered(with e: NSEvent) { NSCursor.resizeFor(vertical: vertical).set() }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { owner?.beginDrag() }
    override func mouseDragged(with e: NSEvent) { NSCursor.resizeFor(vertical: vertical).set(); owner?.dragged() }
    override func mouseUp(with e: NSEvent) { owner?.endDrag() }
}
