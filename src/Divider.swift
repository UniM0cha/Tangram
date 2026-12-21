// 중간 바: 한 화면에서 가려지지 않은 창들이 좌우(또는 위아래)로 맞닿아 있으면, 경계에 마우스를 잠깐 올렸을 때 바가 나타남.
// 바를 끌면 경계 양쪽 창 크기가 같이 바뀜. 평소엔 마우스를 통과시켜서 스크롤바·창 가장자리를 가리지 않음.
// 경계는 맞닿은 곳마다 하나씩 있고, 한 창이 여러 창과 같은 줄에서 맞닿아 있으면 그 경계들은 하나로 합침:
//   왼쪽 1 + 오른쪽 위·아래 2 → 세로 바는 왼쪽 창과 오른쪽 두 창을 같이, 가로 바는 오른쪽 두 창을 조절
//   1/4 네 칸 → 바가 네 개 (위 좌우, 아래 좌우, 왼쪽 위아래, 오른쪽 위아래), 각각 맞닿은 두 창만 조절.
//                네 칸이 만나는 가운데에는 손잡이가 떠서, 끌면 가로·세로 경계가 같이 움직이며 네 창이 한 번에 바뀜.
//                한쪽만 끌어서 가로 경계가 어긋나면 네 칸이 한 점에서 만나지 않게 되는데, 그때 위에서 아래까지 이어진
//                세로 줄은 바 하나가 되어 네 창을 같이 조절
import AppKit
import QuartzCore

final class Divider: NSObject {
    static let shared = Divider()

    struct Win { let pid: pid_t; let frame: CGRect; var z = 0 }
    struct Pair {
        var firsts: [Win], seconds: [Win]   // 왼쪽/위 창들, 오른쪽/아래 창들 (경계를 따라 놓인 순서)
        let vertical: Bool            // true: 세로 경계(좌우 배치)
        var seam: CGFloat             // 경계 중심 좌표 (AX)
        let gap: CGFloat
        var span: ClosedRange<CGFloat> // 경계가 걸친 구간 (vertical 이면 y 범위)
        var edge: CGFloat { seam - gap / 2 }   // 앞쪽(왼쪽/위) 창들의 끝
        var all: [Win] { firsts + seconds }
        /// 창과 자리가 그대로인 같은 경계인지
        func same(_ o: Pair) -> Bool {
            vertical == o.vertical && abs(seam - o.seam) < 1 && span == o.span
                && firsts.map(\.frame) == o.firsts.map(\.frame) && seconds.map(\.frame) == o.seconds.map(\.frame)
        }
        var hit: CGRect {             // 마우스를 올리면 반응하는 영역 (AX)
            vertical ? CGRect(x: seam - 5, y: span.lowerBound, width: 10, height: span.upperBound - span.lowerBound)
                     : CGRect(x: span.lowerBound, y: seam - 5, width: span.upperBound - span.lowerBound, height: 10)
        }
    }

    /// 네 창이 만나는 곳. 가운데 손잡이를 끌면 가로·세로 경계가 같이 움직여 네 창이 한 번에 바뀜
    struct Cross {
        let w: [Win]                  // 왼쪽 위, 오른쪽 위, 왼쪽 아래, 오른쪽 아래
        var x: CGFloat, y: CGFloat    // 왼쪽 창들의 끝, 위 창들의 끝 (AX)
        let gapX: CGFloat, gapY: CGFloat
        var center: CGPoint { CGPoint(x: x + gapX / 2, y: y + gapY / 2) }
        var hit: CGRect { CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22) }
        func same(_ o: Cross) -> Bool { w.map(\.frame) == o.w.map(\.frame) }
    }

    private var panel: NSPanel!
    private var bar: BarView!
    private var timer: Timer?
    private var seams: [Pair] = []   // 지금 화면에 있는 경계 전부
    private var pair: Pair?          // 그중 마우스가 올라간(바를 띄운·끄는) 경계
    private var crosses: [Cross] = []   // 네 창이 만나는 곳 전부
    private var cross: Cross?           // 그중 마우스가 올라간 곳. pair 와 둘 중 하나만 있음
    private var activeHit: CGRect? { cross?.hit ?? pair?.hit }
    private var shown = false
    private var hoverWork: DispatchWorkItem?
    private var monitors: [Any] = []

    // 끄는 중 상태
    struct Side { let el: AXUIElement; let f: CGRect }   // 끄는 창 하나: AX 창 + 끌기 전 자리
    struct Drag {
        let a: [Side], b: [Side]          // 경계 앞쪽(왼쪽/위) 창들, 뒤쪽(오른쪽/아래) 창들
        let enhanced: [AXUIElement]       // 끄는 동안 AXEnhancedUserInterface 를 꺼 둔 앱
        let startMouse: CGPoint
        let startEdge: CGFloat, gap: CGFloat
        let vertical: Bool
    }
    private var drag: Drag?
    struct CrossDrag {                    // 가운데 손잡이를 끄는 중
        let els: [AXUIElement], f: [CGRect]   // 네 창과 끌기 전 자리 (Cross.w 순서)
        let enhanced: [AXUIElement]
        let startMouse: CGPoint, start: CGPoint   // start: 끌기 전 (x, y) 경계
        let gapX: CGFloat, gapY: CGFloat
    }
    /// 가운데 손잡이가 갈 수 있는 범위 (어느 창이 최소 크기에 걸린 자리)
    struct Stops {
        var loX = -CGFloat.infinity, hiX = CGFloat.infinity, loY = -CGFloat.infinity, hiY = CGFloat.infinity
        mutating func tighten(_ o: Stops) { loX = max(loX, o.loX); hiX = min(hiX, o.hiX); loY = max(loY, o.loY); hiY = min(hiY, o.hiY) }
        func clamp(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, loX), hiX), y: min(max(p.y, loY), hiY)) }
    }
    private var xdrag: CrossDrag?
    private var dragging: Bool { drag != nil || xdrag != nil }
    private var lastPoint = CGPoint.zero       // 가운데 손잡이: 마지막으로 넘긴 (x, y) 경계
    private var pendingPoint: CGPoint?         // 다음에 쓸 (x, y) 경계 (pendLock)
    private var workerPoint = CGPoint.zero     // axQ 전용: 마지막으로 쓴 (x, y) 경계
    private var stops = Stops()                // (pendLock)
    private var lastApplied: CGFloat = .nan
    // 앱 창에 크기를 쓰는 일은 메인 스레드 밖(axQ)에서. 예전엔 마우스가 움직일 때마다 메인에서 크기·위치를 3~4번 쓰고 기다려서
    // (느린 앱은 한 번에 20ms 넘음) 바와 커서까지 같이 버벅였음. 지금: 바는 마우스를 바로 따라가고,
    // 창은 뒤에서 '마지막 위치만' 따라감 (쓰는 동안 밀린 위치는 건너뜀)
    private let axQ = DispatchQueue(label: "tangram.divider", qos: .userInteractive)
    private let pendLock = NSLock()
    private var pendingEdge: CGFloat?          // 다음에 쓸 경계 (pendLock)
    private var writing = false                // axQ 가 쓰는 중 (pendLock)
    private var workerLast: CGFloat = .nan     // axQ 전용: 마지막으로 쓴 경계
    // 끄는 중 알게 된, 경계가 갈 수 있는 끝 (pendLock). 음악처럼 최소 높이가 큰 앱은 그보다 더 끌면 창이 화면 밖으로 밀렸다 돌아오고
    // 바도 창 위로 넘어가며 깜빡였음 → 어느 창이 최소 크기에 걸리면 그때 경계를 기억해 두고 바와 경계를 거기서 멈춤
    private var loStop: CGFloat = -.infinity, hiStop: CGFloat = .infinity

    static let thickness: CGFloat = 26   // 패널 폭 (잡기 쉬운 영역)
    static let crossSize: CGFloat = 56   // 가운데 손잡이 패널 한 변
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
            self?.hide(); self?.pair = nil; self?.cross = nil; self?.seams = []; self?.crosses = []
        }
    }

    // MARK: 짝 찾기

    func scan() {
        guard !dragging else { return }
        guard Prefs.divider, AXIsProcessTrusted() else { seams = []; crosses = []; pair = nil; cross = nil; hide(); return }
        (seams, crosses) = Divider.findAll()
        if let old = cross {
            if let c = crosses.first(where: { $0.same(old) }) { cross = c } else { hide(); cross = nil }
            return
        }
        guard let old = pair else { return }
        if let p = seams.first(where: { $0.same(old) }) { pair = p; return }
        // 바를 띄운 경계가 달라짐: 마우스 아래에 같은 방향 경계가 있으면 거기로 옮기고, 없으면 숨김
        let m = Geo.mouseAX()
        if shown, let p = seams.first(where: { $0.vertical == old.vertical && $0.hit.insetBy(dx: -14, dy: -14).contains(m) }) {
            pair = p; place()
        } else { hide(); pair = nil }
    }

    /// 모든 화면의 경계와 네 창이 만나는 곳. 세로 경계가 먼저 (경계가 만나는 곳에서는 세로 바가 뜸)
    static func findAll() -> (seams: [Pair], crosses: [Cross]) {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return ([], []) }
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
        var out: [Pair] = [], xs: [Cross] = []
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
            // 나란히 놓인 창: 앞에 있는 어떤 일반 창과도 겹치지 않는 창 (뒤에 깔려 일부만 보이는 창은 뺌)
            let tiles = on.filter { w in !wins.contains { $0.z < w.z && overlaps($0.frame, w.frame) } }.prefix(maxTiles)
            var found: [Pair] = []
            for (i, a) in tiles.enumerated() { for b in tiles.dropFirst(i + 1) { if let p = pairOf(a, b) { found.append(p) } } }
            let here = crossesOf(found)
            for p in wholeLines(found, seams: merge(found), crosses: here) {
                // 경계의 창들보다 앞에 있는 다른 창(작은 창, 다른 화면에 걸친 창 포함)이 경계를 가리면 안 띄움.
                // 경계 양 끝은 옆 칸 창과 맞닿을 수 있어서 조금 안쪽만 봄
                let ids = Set(p.all.map(\.z)), back = p.all.map(\.z).max() ?? 0
                let area = p.vertical ? p.hit.insetBy(dx: -4, dy: 6) : p.hit.insetBy(dx: 6, dy: -4)
                if cover.contains(where: { $0.z < back && !ids.contains($0.z) && $0.frame.intersects(area) }) { continue }
                out.append(p)
            }
            for c in here {
                let ids = Set(c.w.map(\.z)), back = c.w.map(\.z).max() ?? 0
                if cover.contains(where: { $0.z < back && !ids.contains($0.z) && $0.frame.intersects(c.hit) }) { continue }
                xs.append(c)
            }
        }
        return (out.filter(\.vertical) + out.filter { !$0.vertical }, xs)
    }

    /// 창을 같이 쓰지 않아도 한 줄로 이어진 경계들은 바 하나로 합침. 네 칸에서 오른쪽 위·아래만 끌어 가로 경계가 어긋나면,
    /// 세로 경계는 위 두 창 사이와 아래 두 창 사이로 나뉘어 있어도 위에서 아래까지 한 줄이니 바 하나로 네 창을 같이 조절.
    /// 네 칸이 한 점에서 만나는 줄은 합치지 않음: 토막마다 두 창씩, 네 창은 가운데 손잡이가 맡음
    static func wholeLines(_ pairs: [Pair], seams: [Pair], crosses: [Cross]) -> [Pair] {
        var out = seams
        for l in merge(pairs, line: true) {
            let ids = Set(l.all.map(\.z))
            let parts = seams.filter { p in p.vertical == l.vertical && abs(p.edge - l.edge) <= 3 && p.all.allSatisfy { ids.contains($0.z) } }
            guard parts.count >= 2 else { continue }
            if crosses.contains(where: { c in l.vertical ? abs(c.x - l.edge) <= 3 && l.span.contains(c.center.y)
                                                       : abs(c.y - l.edge) <= 3 && l.span.contains(c.center.x) }) { continue }
            out.removeAll { p in parts.contains { $0.same(p) } }
            out.append(l)
        }
        return out
    }

    /// 네 창이 만나는 곳: 위 좌우 경계와 아래 좌우 경계가 같은 줄이고, 왼쪽 위아래 경계와 오른쪽 위아래 경계도 같은 줄일 때
    static func crossesOf(_ pairs: [Pair]) -> [Cross] {
        let vs = pairs.filter(\.vertical), hs = pairs.filter { !$0.vertical }
        var out: [Cross] = []
        for t in vs {
            for b in vs where t.firsts[0].frame.minY < b.firsts[0].frame.minY && abs(t.edge - b.edge) <= 3 && abs(t.gap - b.gap) <= 3 {
                let (tl, tr, bl, br) = (t.firsts[0], t.seconds[0], b.firsts[0], b.seconds[0])
                guard let l = hs.first(where: { $0.firsts[0].z == tl.z && $0.seconds[0].z == bl.z }),
                      let r = hs.first(where: { $0.firsts[0].z == tr.z && $0.seconds[0].z == br.z }),
                      abs(l.edge - r.edge) <= 3, abs(l.gap - r.gap) <= 3 else { continue }
                out.append(Cross(w: [tl, tr, bl, br], x: t.edge, y: l.edge, gapX: t.gap, gapY: l.gap))
            }
        }
        return out
    }

    static let maxTiles = 12
    /// 두 창이 (맞닿은 정도를 넘어) 겹치는지
    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let i = a.intersection(b)
        return !i.isNull && i.width > 2 && i.height > 2
    }

    /// 같은 줄에 놓인 경계를 하나로 합침: 방향·앞 창 끝·뒤 창 시작이 같고, 창 하나를 같이 쓰면 같은 경계
    /// (왼쪽 창 하나가 오른쪽 위·아래 창과 맞닿은 경우. 네 칸처럼 창을 같이 쓰지 않는 경계는 따로 둠)
    /// line: 창을 같이 쓰지 않아도 창들이 그 줄을 따라 이어져 있으면 합침 (줄 전체)
    static func merge(_ pairs: [Pair], line: Bool = false) -> [Pair] {
        var g = pairs
        func joinable(_ a: Pair, _ b: Pair) -> Bool {
            guard a.vertical == b.vertical, abs(a.edge - b.edge) <= 3, abs(a.gap - b.gap) <= 3 else { return false }
            let ids = Set(a.all.map(\.z))
            if b.all.contains(where: { ids.contains($0.z) }) { return true }
            guard line else { return false }
            func extent(_ p: Pair) -> (CGFloat, CGFloat) {
                let f = p.all.map(\.frame)
                return p.vertical ? (f.map(\.minY).min()!, f.map(\.maxY).max()!) : (f.map(\.minX).min()!, f.map(\.maxX).max()!)
            }
            let (ea, eb) = (extent(a), extent(b))
            return max(ea.0, eb.0) - min(ea.1, eb.1) <= 24
        }
        var again = true
        while again {
            again = false
            search: for i in g.indices {
                for j in g.indices where j > i && joinable(g[i], g[j]) {
                    let b = g.remove(at: j)
                    for w in b.firsts where !g[i].firsts.contains(where: { $0.z == w.z }) { g[i].firsts.append(w) }
                    for w in b.seconds where !g[i].seconds.contains(where: { $0.z == w.z }) { g[i].seconds.append(w) }
                    g[i].span = min(g[i].span.lowerBound, b.span.lowerBound)...max(g[i].span.upperBound, b.span.upperBound)
                    again = true
                    break search
                }
            }
        }
        return g.map { p in
            var p = p
            let v = p.vertical
            let along: (Win) -> CGFloat = { v ? $0.frame.minY : $0.frame.minX }
            p.firsts.sort { along($0) < along($1) }; p.seconds.sort { along($0) < along($1) }
            return p
        }
    }

    static func pairOf(_ a: Win, _ b: Win) -> Pair? {
        let tol: CGFloat = 16
        // 좌우
        do {
            let (l, r) = a.frame.minX <= b.frame.minX ? (a, b) : (b, a)
            let gap = r.frame.minX - l.frame.maxX
            let lo = max(l.frame.minY, r.frame.minY), hi = min(l.frame.maxY, r.frame.maxY)
            if gap >= -2, gap <= tol, hi - lo >= 0.6 * min(l.frame.height, r.frame.height) {
                return Pair(firsts: [l], seconds: [r], vertical: true, seam: l.frame.maxX + gap / 2, gap: gap, span: lo...hi)
            }
        }
        // 위아래
        do {
            let (t, btm) = a.frame.minY <= b.frame.minY ? (a, b) : (b, a)
            let gap = btm.frame.minY - t.frame.maxY
            let lo = max(t.frame.minX, btm.frame.minX), hi = min(t.frame.maxX, btm.frame.maxX)
            if gap >= -2, gap <= tol, hi - lo >= 0.6 * min(t.frame.width, btm.frame.width) {
                return Pair(firsts: [t], seconds: [btm], vertical: false, seam: t.frame.maxY + gap / 2, gap: gap, span: lo...hi)
            }
        }
        return nil
    }

    // MARK: 보이기 / 숨기기

    private func mouseMoved() {
        guard !dragging else { return }
        let m = Geo.mouseAX()
        let c = crosses.first { $0.hit.contains(m) }
        if shown {
            // 바를 따라 네 칸이 만나는 가운데로 들어오면 손잡이로 바꿈
            if cross == nil, let c { pair = nil; cross = c; place(); bar.cursor.set(); return }
            if let h = activeHit, !h.insetBy(dx: -14, dy: -14).contains(m) { hide() }
            return
        }
        let p = c == nil ? seams.first(where: { $0.hit.contains(m) }) : nil
        if NSEvent.pressedMouseButtons == 0, let h = c?.hit ?? p?.hit {
            // 잠깐 머물러야 나타남 (다른 앱에서 끄는 중이면 안 뜸) (지나가기만 하면 안 뜸)
            if hoverWork != nil, activeHit != h { hoverWork?.cancel(); hoverWork = nil }   // 다른 경계로 넘어감: 다시 셈
            cross = c; pair = p
            if hoverWork == nil {
                let w = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.hoverWork = nil
                    if let h = self.activeHit, NSEvent.pressedMouseButtons == 0, h.insetBy(dx: -2, dy: -2).contains(Geo.mouseAX()) { self.show() }
                }
                hoverWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: w)
            }
        } else { hoverWork?.cancel(); hoverWork = nil }
    }

    private func place() {
        if let c = cross {
            let t = Divider.crossSize
            panel.setFrame(Geo.toCocoa(CGRect(x: c.center.x - t / 2, y: c.center.y - t / 2, width: t, height: t)), display: true)
            bar.cross = true
            return
        }
        guard let p = pair else { return }
        let t = Divider.thickness
        let r = p.vertical
            ? CGRect(x: p.seam - t / 2, y: p.span.lowerBound, width: t, height: p.span.upperBound - p.span.lowerBound)
            : CGRect(x: p.span.lowerBound, y: p.seam - t / 2, width: p.span.upperBound - p.span.lowerBound, height: t)
        panel.setFrame(Geo.toCocoa(r), display: true)
        bar.cross = false; bar.vertical = p.vertical
    }

    private func show() {
        guard pair != nil || cross != nil else { return }
        place()
        shown = true
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        bar.setState(.hover)
        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.15; panel.animator().alphaValue = 1 }
        bar.cursor.set()
    }

    func hide() {
        hoverWork?.cancel(); hoverWork = nil
        guard shown, !dragging else { return }
        shown = false
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.18; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in if self?.shown == false { self?.panel.orderOut(nil) } })
        NSCursor.arrow.set()
    }

    // MARK: 끌기

    func beginDrag(at start: CGPoint? = nil) {
        if let c = cross { beginCross(c, at: start); return }
        guard let p = pair else { NSSound.beep(); return }
        func sides(_ ws: [Win]) -> [Side]? {
            var out: [Side] = []
            for w in ws {
                guard let el = AX.window(pid: w.pid, matching: w.frame), Divider.resizable(el) else { return nil }
                out.append(Side(el: el, f: w.frame))
            }
            return out
        }
        guard let a = sides(p.firsts), let b = sides(p.seconds) else { NSSound.beep(); return }
        let enhanced = Divider.enhancedOff(Set(p.all.map(\.pid)))
        // 정수 좌표로: 앞 창들의 끝(edge)을 옮기고, 뒤 창들은 원래 간격(gap)만큼 떨어뜨림
        drag = Drag(a: a, b: b, enhanced: enhanced, startMouse: start ?? Geo.mouseAX(),
                    startEdge: p.edge.rounded(), gap: p.gap.rounded(), vertical: p.vertical)
        lastApplied = p.edge.rounded()
        axQ.sync { workerLast = lastApplied }
        pendLock.lock(); loStop = -.infinity; hiStop = .infinity; pendLock.unlock()
        bar.setState(.dragging)
    }

    /// 끄는 동안 AXEnhancedUserInterface 를 꺼 둠 (켜져 있던 앱만). 끝나면 돌려놓을 앱을 돌려줌
    static func enhancedOff(_ pids: Set<pid_t>) -> [AXUIElement] {
        var out: [AXUIElement] = []
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            if AX.attr(app, "AXEnhancedUserInterface") as? Bool ?? false {
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                out.append(app)
            }
        }
        return out
    }

    static func resizable(_ w: AXUIElement) -> Bool {
        var ok = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &ok) == .success && ok.boolValue
    }

    func dragged(to point: CGPoint? = nil) {
        if let d = xdrag { draggedCross(d, to: point); return }
        guard let d = drag, var p = pair else { return }
        let m = point ?? Geo.mouseAX()
        let v = d.vertical
        let delta = v ? m.x - d.startMouse.x : m.y - d.startMouse.y
        pendLock.lock(); let loS = loStop, hiS = hiStop; pendLock.unlock()
        // 어느 창도 minSize 보다 작아지지 않는 범위
        let lo = max(loS, (d.a.map { v ? $0.f.minX : $0.f.minY }.max() ?? 0) + Divider.minSize)
        let hi = min(hiS, (d.b.map { v ? $0.f.maxX : $0.f.maxY }.min() ?? 0) - Divider.minSize - d.gap)
        guard lo < hi else { return }
        let edge = min(max(d.startEdge + delta, lo), hi).rounded()
        guard edge != lastApplied else { return }
        lastApplied = edge
        p.seam = edge + d.gap / 2; pair = p
        place()                                   // 바는 바로 따라감
        submit(edge)
    }

    /// 창에 쓸 경계를 넘김. 쓰는 중이면 마지막 값만 남겨 두고, 끝나면 그걸 씀
    private func submit(_ edge: CGFloat) {
        pendLock.lock(); pendingEdge = edge
        let start = !writing; if start { writing = true }
        pendLock.unlock()
        guard start, let d = drag else { return }
        axQ.async { [weak self] in
            guard let self else { return }
            while true {
                self.pendLock.lock()
                guard let e = self.pendingEdge else { self.writing = false; self.pendLock.unlock(); return }
                self.pendingEdge = nil
                self.pendLock.unlock()
                let (real, stop) = Divider.apply(edge: e, last: self.workerLast, d: d)
                self.workerLast = real
                if let stop {
                    self.pendLock.lock()
                    switch stop {
                    case .lo: self.loStop = max(self.loStop, real)
                    case .hi: self.hiStop = min(self.hiStop, real)
                    }
                    self.pendLock.unlock()
                }
                if real != e {                        // 최소 크기 때문에 덜 움직였으면 바도 맞춤
                    DispatchQueue.main.async {
                        guard var q = self.pair, self.drag != nil else { return }
                        q.seam = real + d.gap / 2; self.pair = q; self.place()
                    }
                }
            }
        }
    }

    /// 경계 양쪽 창들에 경계를 씀 (axQ). 돌려주는 값: 실제로 놓인 경계, 최소 크기에 걸렸으면 어느 쪽 끝인지.
    /// 크롬·음악처럼 크기가 바뀔 때 다시 그리는 데 오래 걸리는 앱은, 쓸 때마다 그 앱이 끝낼 때까지 기다려야 해서
    /// 창을 차례로 쓰면 (앞 창 + 뒤 창 + 다시 읽기) 시간이 다 더해져 버벅였음.
    /// → 창마다 따로 동시에 씀 (wq). 다 쓴 뒤 줄어든 창이 작아졌을 때(1200pt 아래)만 다시 읽어서 최소 크기에 걸렸는지 확인
    enum Stop { case lo, hi }
    private static let wq = DispatchQueue(label: "tangram.divider.w", qos: .userInteractive, attributes: .concurrent)
    private static let checkBelow: CGFloat = 1200   // 이보다 작아진 창만 최소 크기에 걸렸는지 확인
    private static func apply(edge: CGFloat, last: CGFloat, d: Drag) -> (CGFloat, Stop?) {
        let v = d.vertical, gap = d.gap
        func len(_ r: CGRect) -> CGFloat { v ? r.width : r.height }
        func lo(_ r: CGRect) -> CGFloat { v ? r.minX : r.minY }
        func hi(_ r: CGRect) -> CGFloat { v ? r.maxX : r.maxY }
        func sized(_ r: CGRect, _ l: CGFloat) -> CGSize { v ? CGSize(width: l, height: r.height) : CGSize(width: r.width, height: l) }
        func at(_ r: CGRect, _ o: CGFloat) -> CGPoint { v ? CGPoint(x: o, y: r.minY) : CGPoint(x: r.minX, y: o) }
        let base = last.isNaN ? d.startEdge : last
        let growA = edge > base
        // 최소 크기에 걸린 창이 허락하는 경계 (창마다, 안 걸렸으면 nil)
        let lock = NSLock()
        var stuckA = [CGFloat?](repeating: nil, count: d.a.count), stuckB = [CGFloat?](repeating: nil, count: d.b.count)
        let g = DispatchGroup()
        for (i, s) in d.a.enumerated() {
            g.enter(); wq.async {
                let la = edge - lo(s.f)
                AX.setSize(s.el, sized(s.f, la))
                if !growA, la < checkBelow, let al = AX.frame(s.el).map(len), al - la >= 1 { lock.lock(); stuckA[i] = lo(s.f) + al; lock.unlock() }
                g.leave()
            }
        }
        for (i, s) in d.b.enumerated() {
            g.enter(); wq.async {
                let lb = hi(s.f) - edge - gap
                if growA {
                    // 뒤 창을 줄일 땐 크기를 먼저 쓰고, 작아진 창이면 실제 크기를 다시 읽어서 그 크기로 아래(오른쪽) 끝에 붙임.
                    // 예전엔 최소 크기에 걸려 덜 줄었는데도 원하는 자리로 옮겨서, 창 끝이 화면 밖으로 밀렸다가 다시 돌아왔음
                    var bl: CGFloat?
                    AX.setSize(s.el, sized(s.f, lb))
                    if lb < checkBelow, let r = AX.frame(s.el).map(len), r - lb >= 1 { bl = r }
                    AX.setPos(s.el, at(s.f, hi(s.f) - (bl ?? lb)))
                    if let bl { lock.lock(); stuckB[i] = hi(s.f) - bl - gap; lock.unlock() }
                } else { AX.setPos(s.el, at(s.f, edge + gap)); AX.setSize(s.el, sized(s.f, lb)) }   // 뒤 창 커짐: 위치 먼저
                g.leave()
            }
        }
        g.wait()
        // 뒤 창이 최소 크기에 걸렸으면 나머지 창을 거기에 맞춤 (여럿이 걸렸으면 가장 덜 움직인 곳)
        if let real = stuckB.compactMap({ $0 }).min() {
            for s in d.a { g.enter(); wq.async { AX.setSize(s.el, sized(s.f, real - lo(s.f))); g.leave() } }
            for (i, s) in d.b.enumerated() where stuckB[i] != real {
                g.enter(); wq.async { AX.setPos(s.el, at(s.f, real + gap)); AX.setSize(s.el, sized(s.f, hi(s.f) - real - gap)); g.leave() }
            }
            g.wait()
            return (real, .hi)
        }
        // 앞 창이 최소 크기에 걸렸으면 나머지 창을 거기에 맞춤
        if let real = stuckA.compactMap({ $0 }).max() {
            for (i, s) in d.a.enumerated() where stuckA[i] != real { g.enter(); wq.async { AX.setSize(s.el, sized(s.f, real - lo(s.f))); g.leave() } }
            for s in d.b { g.enter(); wq.async { AX.setPos(s.el, at(s.f, real + gap)); AX.setSize(s.el, sized(s.f, hi(s.f) - real - gap)); g.leave() } }
            g.wait()
            return (real, .lo)
        }
        return (edge, nil)
    }

    // MARK: 가운데 손잡이 끌기 (네 창)

    private func beginCross(_ c: Cross, at start: CGPoint?) {
        var els: [AXUIElement] = []
        for w in c.w {
            guard let el = AX.window(pid: w.pid, matching: w.frame), Divider.resizable(el) else { NSSound.beep(); return }
            els.append(el)
        }
        xdrag = CrossDrag(els: els, f: c.w.map(\.frame), enhanced: Divider.enhancedOff(Set(c.w.map(\.pid))),
                          startMouse: start ?? Geo.mouseAX(), start: CGPoint(x: c.x.rounded(), y: c.y.rounded()),
                          gapX: c.gapX.rounded(), gapY: c.gapY.rounded())
        lastPoint = xdrag!.start
        axQ.sync { workerPoint = lastPoint }
        pendLock.lock(); stops = Stops(); pendLock.unlock()
        bar.setState(.dragging)
    }

    private func draggedCross(_ d: CrossDrag, to point: CGPoint?) {
        guard var c = cross else { return }
        let m = point ?? Geo.mouseAX(), f = d.f
        pendLock.lock(); let s = stops; pendLock.unlock()
        // 어느 창도 minSize 보다 작아지지 않는 범위
        let loX = max(s.loX, max(f[0].minX, f[2].minX) + Divider.minSize), hiX = min(s.hiX, min(f[1].maxX, f[3].maxX) - Divider.minSize - d.gapX)
        let loY = max(s.loY, max(f[0].minY, f[1].minY) + Divider.minSize), hiY = min(s.hiY, min(f[2].maxY, f[3].maxY) - Divider.minSize - d.gapY)
        guard loX < hiX, loY < hiY else { return }
        let pt = CGPoint(x: min(max(d.start.x + m.x - d.startMouse.x, loX), hiX).rounded(),
                         y: min(max(d.start.y + m.y - d.startMouse.y, loY), hiY).rounded())
        guard pt != lastPoint else { return }
        lastPoint = pt
        c.x = pt.x; c.y = pt.y; cross = c
        place()                                   // 손잡이는 바로 따라감
        submitCross(pt)
    }

    /// submit 과 같음: 쓰는 중이면 마지막 값만 남겨 두고, 끝나면 그걸 씀
    private func submitCross(_ pt: CGPoint) {
        pendLock.lock(); pendingPoint = pt
        let start = !writing; if start { writing = true }
        pendLock.unlock()
        guard start, let d = xdrag else { return }
        axQ.async { [weak self] in
            guard let self else { return }
            while true {
                self.pendLock.lock()
                guard let e = self.pendingPoint else { self.writing = false; self.pendLock.unlock(); return }
                self.pendingPoint = nil
                self.pendLock.unlock()
                let (real, stop) = Divider.applyCross(e, last: self.workerPoint, d: d)
                self.workerPoint = real
                if let stop { self.pendLock.lock(); self.stops.tighten(stop); self.pendLock.unlock() }
                if real != e {                        // 최소 크기 때문에 덜 움직였으면 손잡이도 맞춤
                    DispatchQueue.main.async {
                        guard var q = self.cross, self.xdrag != nil else { return }
                        q.x = real.x; q.y = real.y; self.cross = q; self.place()
                    }
                }
            }
        }
    }

    /// 네 창에 (x, y) 경계를 씀 (axQ). 돌려주는 값: 실제로 놓인 경계, 최소 크기에 걸렸으면 거기서 알게 된 범위
    private static func applyCross(_ e: CGPoint, last: CGPoint, d: CrossDrag) -> (CGPoint, Stops?) {
        // i: 0 왼쪽 위, 1 오른쪽 위, 2 왼쪽 아래, 3 오른쪽 아래. 바깥쪽 끝은 끌기 전 그대로 두고 안쪽 끝만 경계에 맞춤
        func target(_ i: Int, _ p: CGPoint) -> CGRect {
            let f = d.f[i], right = i % 2 == 1, bottom = i >= 2
            let x0 = right ? p.x + d.gapX : f.minX, x1 = right ? f.maxX : p.x
            let y0 = bottom ? p.y + d.gapY : f.minY, y1 = bottom ? f.maxY : p.y
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
        let lock = NSLock()
        var stop = Stops(), stuck = false
        let g = DispatchGroup()
        for i in 0..<4 {
            g.enter(); wq.async {
                let el = d.els[i], from = target(i, last), r = target(i, e)
                let shrink = r.width <= from.width && r.height <= from.height, grow = r.width >= from.width && r.height >= from.height
                if i == 0 { AX.setSize(el, r.size) }                                   // 왼쪽 위 창은 자리가 안 바뀜
                else if shrink { AX.setSize(el, r.size); AX.setPos(el, r.origin) }     // 줄어듦: 크기 먼저 (먼저 옮기면 화면 밖으로 밀림)
                else if grow { AX.setPos(el, r.origin); AX.setSize(el, r.size) }       // 커짐: 위치 먼저
                else { AX.setSize(el, r.size); AX.setPos(el, r.origin); AX.setSize(el, r.size) }
                // 줄어든 쪽이 작아졌을 때만 다시 읽어서 최소 크기에 걸렸는지 확인
                let checkW = r.width < from.width && r.width < checkBelow, checkH = r.height < from.height && r.height < checkBelow
                if checkW || checkH, let a = AX.frame(el) {
                    let f = d.f[i]
                    lock.lock()
                    if checkW, a.width - r.width >= 1 {
                        stuck = true
                        if i % 2 == 1 { stop.hiX = min(stop.hiX, f.maxX - a.width - d.gapX) } else { stop.loX = max(stop.loX, f.minX + a.width) }
                    }
                    if checkH, a.height - r.height >= 1 {
                        stuck = true
                        if i >= 2 { stop.hiY = min(stop.hiY, f.maxY - a.height - d.gapY) } else { stop.loY = max(stop.loY, f.minY + a.height) }
                    }
                    lock.unlock()
                }
                g.leave()
            }
        }
        g.wait()
        guard stuck else { return (e, nil) }
        // 어느 창이 최소 크기에 걸림: 네 창을 그 창이 허락하는 자리에 다시 맞춤
        let real = stop.clamp(e)
        for i in 0..<4 {
            g.enter(); wq.async {
                let r = target(i, real)
                AX.setSize(d.els[i], r.size); AX.setPos(d.els[i], r.origin); AX.setSize(d.els[i], r.size)
                g.leave()
            }
        }
        g.wait()
        return (real, stop)
    }

    /// 테스트: n 번째 경계를 dx 만큼 끌기
    func testDrag(_ dx: CGFloat, seam n: Int = 0) {
        (seams, crosses) = Divider.findAll()
        guard seams.indices.contains(n) else { print("no pair"); return }
        pair = seams[n]; cross = nil
        let p = seams[n]
        let s = p.vertical ? CGPoint(x: p.seam, y: 0) : CGPoint(x: 0, y: p.seam)
        beginDrag(at: s)
        for i in 1...20 {
            let k = dx * CGFloat(i) / 20
            dragged(to: p.vertical ? CGPoint(x: s.x + k, y: 0) : CGPoint(x: 0, y: s.y + k))
        }
        axQ.sync {}
        drag.map { d in print("a \(d.a.map { Geo.short(AX.frame($0.el) ?? .zero) })  b \(d.b.map { Geo.short(AX.frame($0.el) ?? .zero) })") }
        endDrag()
    }

    /// 테스트: 네 창이 만나는 가운데를 (dx, dy) 만큼 끌기
    func testCross(_ dx: CGFloat, _ dy: CGFloat) {
        (seams, crosses) = Divider.findAll()
        guard let c = crosses.first else { print("no cross"); return }
        cross = c; pair = nil
        beginDrag(at: c.center)
        for i in 1...20 {
            let k = CGFloat(i) / 20
            dragged(to: CGPoint(x: c.center.x + dx * k, y: c.center.y + dy * k))
        }
        axQ.sync {}
        xdrag.map { d in print("cross \(d.els.map { Geo.short(AX.frame($0) ?? .zero) })") }
        endDrag()
    }

    func endDrag() {
        guard dragging else { return }
        axQ.sync {}                                   // 뒤에서 쓰던 마지막 위치까지 다 쓴 뒤에 끝냄
        workerLast = .nan
        for app in (drag?.enhanced ?? []) + (xdrag?.enhanced ?? []) { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        drag = nil; xdrag = nil
        bar.setState(.hover)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            let (oldP, oldC) = (self.pair, self.cross)
            (self.seams, self.crosses) = Divider.findAll()
            // 끌던 경계(손잡이)가 옮겨진 자리에 그대로 있으면 이어서 잡고, 없으면 숨김
            self.pair = oldP.flatMap { o in self.seams.first { $0.vertical == o.vertical && abs($0.seam - o.seam) < 3 && $0.span.overlaps(o.span) } }
            self.cross = oldC.flatMap { o in self.crosses.first { abs($0.x - o.x) < 3 && abs($0.y - o.y) < 3 } }
            if let h = self.activeHit { self.place(); if !h.insetBy(dx: -14, dy: -14).contains(Geo.mouseAX()) { self.hide() } } else { self.hide() }
        }
    }
}

extension NSCursor {
    static func resizeFor(vertical: Bool) -> NSCursor { vertical ? .resizeLeftRight : .resizeUpDown }
}

/// 바 모양: 경계를 따라 얇은 반투명 줄 + 가운데 손잡이. 네 창이 만나는 곳(cross)에서는 열십자 줄 + 둥근 손잡이
final class BarView: NSView {
    enum State { case hover, dragging }
    weak var owner: Divider?
    var vertical = true { didSet { needsLayout = true } }
    var cross = false { didSet { needsLayout = true } }
    private var state = State.hover
    var cursor: NSCursor { cross ? (state == .dragging ? .closedHand : .openHand) : .resizeFor(vertical: vertical) }
    private let line = CALayer(), line2 = CALayer(), grip = CALayer()
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(line); layer?.addSublayer(line2); layer?.addSublayer(grip)
        line.cornerRadius = 3; line2.cornerRadius = 3
        grip.cornerRadius = 2.5
        line.shadowOpacity = 0.25; line.shadowRadius = 4; line.shadowOffset = .zero
    }
    required init?(coder: NSCoder) { fatalError() }

    func setState(_ s: State) {
        state = s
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
        line2.backgroundColor = line.backgroundColor; line2.borderColor = line.borderColor; line2.borderWidth = line.borderWidth
        CATransaction.commit()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let b = bounds, w: CGFloat = 6, gl: CGFloat = min(56, (vertical ? b.height : b.width) * 0.3)
        line2.isHidden = !cross
        grip.cornerRadius = cross ? 6 : 2.5
        if cross {
            line.frame = CGRect(x: b.midX - w / 2, y: 0, width: w, height: b.height)
            line2.frame = CGRect(x: 0, y: b.midY - w / 2, width: b.width, height: w)
            grip.frame = CGRect(x: b.midX - 6, y: b.midY - 6, width: 12, height: 12)
        } else if vertical {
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
    override func cursorUpdate(with e: NSEvent) { cursor.set() }
    override func mouseMoved(with e: NSEvent) { cursor.set() }
    override func mouseEntered(with e: NSEvent) { cursor.set() }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { owner?.beginDrag() }
    override func mouseDragged(with e: NSEvent) { cursor.set(); owner?.dragged() }
    override func mouseUp(with e: NSEvent) { owner?.endDrag() }
}
