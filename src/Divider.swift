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

    struct Win { let pid: pid_t; let wid: CGWindowID; let frame: CGRect; var z = 0 }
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
    /// 바가 실제로 떠 있는 동안(shown == true)에만 가림 여부를 확인하는 짧은 타이머. 유휴 상태에서는 nil로 깨어남 0회 유지.
    private var shownTimer: Timer?
    private var seams: [Pair] = []   // 지금 화면에 있는 경계 전부
    private var pair: Pair?          // 그중 마우스가 올라간(바를 띄운·끄는) 경계
    private var crosses: [Cross] = []   // 네 창이 만나는 곳 전부
    private var cross: Cross?           // 그중 마우스가 올라간 곳. pair 와 둘 중 하나만 있음
    private var activeHit: CGRect? { cross?.hit ?? pair?.hit }
    private var shown = false
    private var screenAsleep = false
    private var hoverWork: DispatchWorkItem?
    private var monitors: [Any] = []

    // 끄는 중 상태
    struct Side { let el: AXUIElement; let pid: pid_t; let wid: CGWindowID; let f: CGRect }   // 끄는 창 하나: AX 창 + 앱/창 번호 + 끌기 전 자리
    struct Drag {
        let a: [Side], b: [Side]          // 경계 앞쪽(왼쪽/위) 창들, 뒤쪽(오른쪽/아래) 창들
        let bounds: CGRect                // 화면 표시 영역 (AX 좌표)
        let pids: Set<pid_t>
        let startMouse: CGPoint
        let startEdge: CGFloat, gap: CGFloat
        let vertical: Bool
    }
    private var drag: Drag?
    struct CrossDrag {                    // 가운데 손잡이를 끄는 중
        let els: [AXUIElement], pidList: [pid_t], wids: [CGWindowID], f: [CGRect]   // 네 창과 앱/창 번호, 끌기 전 자리 (Cross.w 순서)
        let bounds: CGRect
        let pids: Set<pid_t>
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
    private var workerPoint = CGPoint.zero     // axQ 전용: 마지막으로 쓴 (x, y) 경계
    private var stops = Stops()                // (pendLock)
    private var lastApplied: CGFloat = .nan
    // 앱 창에 크기를 쓰는 일은 메인 스레드 밖(axQ)에서. 예전엔 마우스가 움직일 때마다 메인에서 크기·위치를 3~4번 쓰고 기다려서
    // (느린 앱은 한 번에 20ms 넘음) 바와 커서까지 같이 버벅였음. 지금: 바는 마우스를 바로 따라가고,
    // 창은 axQ에서 가장 최신 마우스 위치만 즉시 이어 써서 최소 입력 지연과 최소 외곽 흔들림을 유지한다.
    // 백그라운드 경계 스캔: 애니메이션 중 메인 스레드 방해와 유휴 CPU 소모를 막는다.
    private let scanQ = DispatchQueue(label: "tangram.divider.scan", qos: .utility)
    private var scanInFlight = false           // 메인 스레드 전용
    private var lastWindowSig: Int = 0         // scanQ 전용: 직전 창 목록 시그니처
    private var lastMouseScan: CFTimeInterval = 0
    private var postMoveScanWork: DispatchWorkItem?
    private let axQ = DispatchQueue(label: "tangram.divider", qos: .userInteractive)
    private var activeEnhanced: [AXUIElement] = []   // axQ 전용: 끄는 동안 꺼 둔 앱
    private let pendLock = NSLock()
    private var dragGen = 0                    // 드래그 세션 번호 (pendLock)
    private var writingGen = 0                 // axQ에서 실행 중인 세션 번호 (pendLock)
    private var pendingEdge: (gen: Int, edge: CGFloat)?   // 다음에 쓸 경계 (pendLock)
    private var pendingPoint: (gen: Int, pt: CGPoint)?    // 다음에 쓸 (x, y) 경계 (pendLock)
    private var workerLast: CGFloat = .nan     // axQ 전용: 마지막으로 쓴 경계
    // 끄는 중 알게 된, 경계가 갈 수 있는 끝 (pendLock). 음악처럼 최소 높이가 큰 앱은 그보다 더 끌면 창이 화면 밖으로 밀렸다 돌아오고
    // 바도 창 위로 넘어가며 깜빡였음 → 어느 창이 최소 크기에 걸리면 그때 경계를 기억해 두고 바와 경계를 거기서 멈춤
    private var loStop: CGFloat = -.infinity, hiStop: CGFloat = .infinity

    static let thickness: CGFloat = 26   // 패널 폭 (잡기 쉬운 영역)
    static let crossSize: CGFloat = 56   // 가운데 손잡이 패널 한 변
    static let minSize: CGFloat = 240    // 창이 이보다 작아지지 않게

    deinit {
        shownTimer?.invalidate()
        postMoveScanWork?.cancel()
    }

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

        // 유휴 0.6초 상시 폴링을 없애고 이벤트 기반(앱 전환·배치 완료·마우스 드래그 종료·마우스 이동)으로만 갱신한다.
        // 바가 떠 있는 동안에만 shownTimer로 가림 여부를 감시하고 숨기면 즉시 정지해 유휴 깨어남을 0회로 유지한다.
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in self?.mouseMoved() } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] e in self?.mouseMoved(); return e } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            guard let self, Prefs.divider, !self.dragging else { return }
            self.schedulePostMoveScan(delay: 0.08)
        } as Any)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.hide(); self?.pair = nil; self?.cross = nil; self?.seams = []; self?.crosses = []
            self?.scan(force: true)
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scan()
        }
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screenAsleep = true
            self?.hide()
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screenAsleep = false
            self?.scan(force: true)
        }
        Tiler.shared.onIdle = { [weak self] in self?.schedulePostMoveScan() }
        scan(force: true)
    }

    private func syncShownTimer() {
        if shown && !dragging && Prefs.divider && !screenAsleep {
            guard shownTimer == nil else { return }
            shownTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.scan() }
        } else {
            shownTimer?.invalidate()
            shownTimer = nil
        }
    }

    /// Tiler 창 배치나 수동 창 드래그가 끝난 직후 경계 목록을 1회 갱신한다.
    func schedulePostMoveScan(delay: Double = 0.05) {
        guard Prefs.divider, !screenAsleep else { return }
        postMoveScanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.postMoveScanWork = nil
            self?.scan(force: true)
        }
        postMoveScanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 짝 찾기

    struct ScreenSnap { let frame: CGRect; let visible: CGRect }

    func scan(force: Bool = false) {
        // 드래그 중·화면 슬립·Tiler 스프링 애니메이션 중에는 스캔을 멈춰 메인 스레드·WindowServer 경합과 전력 소모를 없앤다.
        guard !dragging, !screenAsleep, !Tiler.shared.isAnimating else { return }
        guard Prefs.divider, AXIsProcessTrusted() else {
            seams = []; crosses = []; pair = nil; cross = nil; hide(); syncShownTimer()
            scanQ.async { [weak self] in self?.lastWindowSig = 0 }
            return
        }
        guard !scanInFlight else { return }
        // CGWindowListCopyWindowInfo는 메인 스레드에서 호출해 SkyLight CATransaction 락 경합을 원천 차단하고,
        // 시그니처 비교·O(N²) 경계 계산만 백그라운드 scanQ에서 수행한다.
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return }
        scanInFlight = true
        let mouse = Geo.mouseAX()
        let screens = NSScreen.screens.map { ScreenSnap(frame: Geo.toAX($0.frame), visible: Geo.visible($0)) }
        scanQ.async { [weak self] in
            guard let self else { return }
            let sig = Divider.windowSignature(list)
            if !force && sig == self.lastWindowSig {
                DispatchQueue.main.async { self.scanInFlight = false }
                return
            }
            self.lastWindowSig = sig
            let found = Divider.findAll(from: list, screens: screens, mouse: mouse)
            DispatchQueue.main.async {
                self.scanInFlight = false
                guard !self.dragging, !Tiler.shared.isAnimating, Prefs.divider else { return }
                self.applyScanned(found.seams, found.crosses)
            }
        }
    }

    private func applyScanned(_ newSeams: [Pair], _ newCrosses: [Cross]) {
        seams = newSeams
        crosses = newCrosses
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

    private static func windowSignature(_ list: [[String: Any]]) -> Int {
        let me = getpid()
        var h = Hasher()
        for d in list {
            guard let layer = d[kCGWindowLayer as String] as? Int, layer < 20,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd), r.width > 1, r.height > 1 else { continue }
            h.combine(d[kCGWindowNumber as String] as? Int ?? 0)
            h.combine(layer)
            h.combine(Int(r.minX.rounded()))
            h.combine(Int(r.minY.rounded()))
            h.combine(Int(r.width.rounded()))
            h.combine(Int(r.height.rounded()))
        }
        return h.finalize()
    }

    /// 모든 화면의 경계와 네 창이 만나는 곳. 세로 경계가 먼저 (경계가 만나는 곳에서는 세로 바가 뜸)
    static func findAll() -> (seams: [Pair], crosses: [Cross]) {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return ([], []) }
        let mouse = Geo.mouseAX()
        let screens = NSScreen.screens.map { ScreenSnap(frame: Geo.toAX($0.frame), visible: Geo.visible($0)) }
        return findAll(from: list, screens: screens, mouse: mouse)
    }

    private static func findAll(from list: [[String: Any]], screens rawScreens: [ScreenSnap], mouse: CGPoint) -> (seams: [Pair], crosses: [Cross]) {
        let me = getpid()
        var wins: [Win] = []      // 짝 후보: 일반 창, 앞 → 뒤 순서
        var cover: [Win] = []     // 가림 검사용: 크기 상관없이 일반·떠 있는 창 전부
        for (z, d) in list.enumerated() {
            guard let layer = d[kCGWindowLayer as String] as? Int, layer < 20,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd), r.width > 1, r.height > 1 else { continue }
            let wid = CGWindowID(d[kCGWindowNumber as String] as? Int ?? 0)
            let w = Win(pid: pid, wid: wid, frame: r, z: z)
            cover.append(w)
            if layer == 0, r.width >= 160, r.height >= 160 { wins.append(w) }
        }
        var out: [Pair] = [], xs: [Cross] = []
        // 마우스가 있는 화면부터
        let screens = rawScreens.sorted { a, _ in a.frame.contains(mouse) }
        for s in screens {
            let vf = s.visible
            let on = wins.filter { vf.insetBy(dx: -4, dy: -4).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            guard on.count >= 2 else { continue }
            // 전체 화면·Split View(메뉴 막대까지 덮는 창)에서는 시스템 경계가 따로 있으니 안 띄움
            let full = s.frame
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
        guard !dragging, !screenAsleep, Prefs.divider else { return }
        if !shown {
            let now = CACurrentMediaTime()
            if now - lastMouseScan > 0.35 {
                lastMouseScan = now
                scan()
            }
        }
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

    private func applyPanelFrame(_ r: CGRect) {
        let target = Geo.toCocoa(r)
        // 드래그 중에는 크기가 변하지 않으므로 setFrameOrigin으로 불필요한 BarView.layout·NSTrackingArea 재생성을 막는다.
        if panel.frame.size == target.size {
            panel.setFrameOrigin(target.origin)
        } else {
            panel.setFrame(target, display: true)
        }
    }

    private func place() {
        if let c = cross {
            let t = Divider.crossSize
            applyPanelFrame(CGRect(x: c.center.x - t / 2, y: c.center.y - t / 2, width: t, height: t))
            bar.cross = true
            return
        }
        guard let p = pair else { return }
        let t = Divider.thickness
        let r = p.vertical
            ? CGRect(x: p.seam - t / 2, y: p.span.lowerBound, width: t, height: p.span.upperBound - p.span.lowerBound)
            : CGRect(x: p.span.lowerBound, y: p.seam - t / 2, width: p.span.upperBound - p.span.lowerBound, height: t)
        applyPanelFrame(r)
        bar.cross = false; bar.vertical = p.vertical
    }

    private func show() {
        guard pair != nil || cross != nil else { return }
        place()
        shown = true
        syncShownTimer()
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        bar.setState(.hover)
        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.15; panel.animator().alphaValue = 1 }
        bar.cursor.set()
    }

    func hide() {
        hoverWork?.cancel(); hoverWork = nil
        guard shown, !dragging else { syncShownTimer(); return }
        shown = false
        syncShownTimer()
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.18; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in if self?.shown == false { self?.panel.orderOut(nil) } })
        NSCursor.arrow.set()
    }

    // MARK: 끌기

    /// 여러 창의 AX 요소와 크기 조절 가능 여부를 병렬로 조회해 다중 무거운 앱의 스플릿 바 클릭 지연을 줄인다.
    private static func resolveSides(_ ws: [Win]) -> [Side]? {
        if ws.count <= 1 {
            guard let w = ws.first, let el = AX.window(pid: w.pid, wid: w.wid, matching: w.frame), resizable(el) else {
                return ws.isEmpty ? [] : nil
            }
            return [Side(el: el, pid: w.pid, wid: w.wid, f: w.frame)]
        }
        var out = [Side?](repeating: nil, count: ws.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: ws.count) { i in
            let w = ws[i]
            guard let el = AX.window(pid: w.pid, wid: w.wid, matching: w.frame), resizable(el) else { return }
            let side = Side(el: el, pid: w.pid, wid: w.wid, f: w.frame)
            lock.lock(); out[i] = side; lock.unlock()
        }
        let resolved = out.compactMap { $0 }
        return resolved.count == ws.count ? resolved : nil
    }

    func beginDrag(at start: CGPoint? = nil) {
        if let c = cross { beginCross(c, at: start); return }
        guard let p = pair else { NSSound.beep(); return }
        // 앞쪽·뒤쪽 창을 한 번의 병렬 배치로 함께 조회한다.
        guard let allSides = Divider.resolveSides(p.firsts + p.seconds) else { NSSound.beep(); return }
        let a = Array(allSides.prefix(p.firsts.count))
        let b = Array(allSides.dropFirst(p.firsts.count))
        let screen = Geo.screen(for: p.firsts[0].frame)
        let bounds = Geo.visible(screen)
        let pids = Set(p.all.map(\.pid))
        let startEdge = p.edge.rounded()
        // 정수 좌표로: 앞 창들의 끝(edge)을 옮기고, 뒤 창들은 원래 간격(gap)만큼 떨어뜨림
        drag = Drag(a: a, b: b, bounds: bounds, pids: pids, startMouse: start ?? Geo.mouseAX(),
                    startEdge: startEdge, gap: p.gap.rounded(), vertical: p.vertical)
        syncShownTimer()
        lastApplied = startEdge
        pendLock.lock()
        dragGen += 1
        pendingEdge = nil; pendingPoint = nil; loStop = -.infinity; hiStop = .infinity
        pendLock.unlock()
        axQ.async { [weak self] in
            guard let self else { return }
            self.workerLast = startEdge
            self.activeEnhanced = Divider.enhancedOff(pids)
        }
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
        guard let d = drag else { return }
        pendLock.lock()
        let gen = dragGen
        pendingEdge = (gen, edge)
        let start = writingGen != gen
        if start { writingGen = gen }
        pendLock.unlock()
        guard start else { return }
        axQ.async { [weak self] in
            guard let self else { return }
            while true {
                self.pendLock.lock()
                guard let item = self.pendingEdge, item.gen == gen else {
                    if self.writingGen == gen { self.writingGen = 0 }
                    self.pendLock.unlock()
                    return
                }
                self.pendingEdge = nil
                self.pendLock.unlock()
                let e = item.edge
                let (real, stop) = Divider.apply(edge: e, last: self.workerLast, d: d)
                self.workerLast = real
                if let stop {
                    self.pendLock.lock()
                    if self.dragGen == gen {
                        switch stop {
                        case .lo: self.loStop = max(self.loStop, real)
                        case .hi: self.hiStop = min(self.hiStop, real)
                        }
                    }
                    self.pendLock.unlock()
                }
                if real != e {                        // 최소 크기 때문에 덜 움직였으면 바도 맞춤
                    DispatchQueue.main.async {
                        guard var q = self.pair, self.drag != nil else { return }
                        self.lastApplied = real
                        q.seam = real + d.gap / 2; self.pair = q; self.place()
                    }
                }
            }
        }
    }

    /// 경계 양쪽 창들에 경계를 씀 (axQ). 돌려주는 값: 실제로 놓인 경계, 최소 크기에 걸렸으면 어느 쪽 끝인지.
    /// 크롬·음악처럼 크기가 바뀔 때 다시 그리는 데 오래 걸리는 앱은, 쓸 때마다 그 앱이 끝낼 때까지 기다려야 해서
    /// 창을 차례로 쓰면 (앞 창 + 뒤 창 + 다시 읽기) 시간이 다 더해져 버벅였음.
    /// → 창마다 따로 동시에 쓰고 (wq), 위치·크기가 모두 변하는 창은 FrameOrder.plan 으로 안전한 병렬/순서 쓰기를 적용한다.
    ///   줄어든 창이 작아졌을 때(1200pt 아래)는 크기 속성만(AX.size, 1회 IPC) 다시 읽어 최소 크기에 걸렸는지 확인한다.
    /// 창별로 통과 확인된 최소 안전 크기를 짧게(30초) 캐시한다.
    /// 이미 줄어들었던 안전 구간을 왕복할 때는 매 프레임 동기 AX.size 재조회를 생략하고 빠른 병렬 쓰기를 사용한다.
    final class SafeShrinkCache {
        private struct Entry { var minW: CGFloat?; var minH: CGFloat?; var at: CFTimeInterval }
        private let lock = NSLock()
        private let ttl: CFTimeInterval = 30
        private var entries: [CGWindowID: Entry] = [:]

        func isSafe(wid: CGWindowID, vertical: Bool, length: CGFloat, now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
            guard wid != 0 else { return false }
            lock.lock(); defer { lock.unlock() }
            guard let e = entries[wid], now - e.at < ttl else { return false }
            guard let known = vertical ? e.minW : e.minH else { return false }
            return length >= known
        }

        func recordSuccess(wid: CGWindowID, vertical: Bool, length: CGFloat, now: CFTimeInterval = CACurrentMediaTime()) {
            guard wid != 0 else { return }
            lock.lock(); defer { lock.unlock() }
            if entries.count >= 64, entries[wid] == nil {
                entries = entries.filter { now - $0.value.at < ttl }
                if entries.count >= 64 { entries.removeAll() }
            }
            var e = entries[wid] ?? Entry(minW: nil, minH: nil, at: now)
            if now - e.at >= ttl { e = Entry(minW: nil, minH: nil, at: now) }
            if vertical { e.minW = e.minW.map { min($0, length) } ?? length }
            else { e.minH = e.minH.map { min($0, length) } ?? length }
            e.at = now
            entries[wid] = e
        }

        func recordStuck(wid: CGWindowID, vertical: Bool, actual: CGFloat, now: CFTimeInterval = CACurrentMediaTime()) {
            guard wid != 0 else { return }
            lock.lock(); defer { lock.unlock() }
            var e = entries[wid] ?? Entry(minW: nil, minH: nil, at: now)
            let floor = actual + 2
            if vertical { e.minW = e.minW.map { max($0, floor) } ?? floor }
            else { e.minH = e.minH.map { max($0, floor) } ?? floor }
            e.at = now
            entries[wid] = e
        }
    }

    /// 창별 최근 드래그 AX 쓰기 소요 시간을 짧게(30초) 추적한다.
    /// 무거운 창(IntelliJ·Chrome)과 가벼운 창(Finder·Terminal)을 함께 끌 때,
    /// 느린 창을 먼저 쓰고 끝난 직후 빠른 창을 써서 두 창이 같은 vsync에 맞물리게 한다.
    final class PaneTiming {
        private struct Entry { var est: Double; var at: CFTimeInterval }
        private let lock = NSLock()
        private let ttl: CFTimeInterval = 30
        private var entries: [CGWindowID: Entry] = [:]

        func estimate(wid: CGWindowID, now: CFTimeInterval = CACurrentMediaTime()) -> Double? {
            guard wid != 0 else { return nil }
            lock.lock(); defer { lock.unlock() }
            guard let e = entries[wid], now - e.at < ttl else { return nil }
            return e.est
        }

        func record(wid: CGWindowID, seconds: Double, now: CFTimeInterval = CACurrentMediaTime()) {
            guard wid != 0, seconds.isFinite, seconds > 0 else { return }
            let s = min(seconds, 0.06)
            lock.lock(); defer { lock.unlock() }
            if entries.count >= 64, entries[wid] == nil {
                entries = entries.filter { now - $0.value.at < ttl }
                if entries.count >= 64 { entries.removeAll() }
            }
            if var e = entries[wid], now - e.at < ttl {
                let alpha = s > e.est ? 0.40 : 0.15
                e.est += (s - e.est) * alpha
                e.at = now
                entries[wid] = e
            } else {
                entries[wid] = Entry(est: s, at: now)
            }
        }

        /// 무거운 창(>= 8ms)과 함께 끌 때 확실히 빠른 창(차이 >= 5ms, 40% 이하)만 2차 파동으로 넘긴다.
        /// 가벼운 창끼리(1~5ms)나 무거운 창끼리는 항상 false로 순수 병렬 실행을 유지한다.
        static func shouldDeferFastPane(estimate: Double?, maxEstimate: Double) -> Bool {
            guard let est = estimate, maxEstimate >= 0.008 else { return false }
            return (maxEstimate - est) >= 0.005 && est <= maxEstimate * 0.40
        }
    }

    enum Stop { case lo, hi }
    private static let wq = DispatchQueue(label: "tangram.divider.w", qos: .userInteractive, attributes: .concurrent)
    private static let posQ = DispatchQueue(label: "tangram.divider.pos", qos: .userInteractive, attributes: .concurrent)
    private static let shrinkCache = SafeShrinkCache()
    private static let paneTiming = PaneTiming()
    private static let checkBelow: CGFloat = 1200   // 이보다 작아진 창만 최소 크기에 걸렸는지 확인

    private static func paneEstimate(wid: CGWindowID, pid: pid_t, now: CFTimeInterval) -> Double? {
        paneTiming.estimate(wid: wid, now: now) ?? Tiler.shared.timing(for: pid).currentEstimate
    }

    private static func setRect(_ el: AXUIElement, from: CGRect, to: CGRect, bounds: CGRect?) {
        let move = to.origin != from.origin
        let size = to.size != from.size
        guard move else {
            if size { AX.setSize(el, to.size) }
            return
        }
        guard size else { AX.setPos(el, to.origin); return }
        switch FrameOrder.plan(from: from, to: to, bounds: bounds, allowParallel: true) {
        case .parallel:
            let g = DispatchGroup()
            posQ.async(group: g) { AX.setPos(el, to.origin) }
            AX.setSize(el, to.size)
            g.wait()
        case .moveFirst:
            AX.setPos(el, to.origin)
            AX.setSize(el, to.size)
        case .resizeFirst:
            AX.setSize(el, to.size)
            AX.setPos(el, to.origin)
        case .via(let point):
            AX.setPos(el, point)
            AX.setSize(el, to.size)
            AX.setPos(el, to.origin)
        }
    }

    private static func apply(edge: CGFloat, last: CGFloat, d: Drag) -> (CGFloat, Stop?) {
        let v = d.vertical, gap = d.gap
        func sizeLen(_ s: CGSize) -> CGFloat { v ? s.width : s.height }
        func lo(_ r: CGRect) -> CGFloat { v ? r.minX : r.minY }
        func hi(_ r: CGRect) -> CGFloat { v ? r.maxX : r.maxY }
        func sized(_ r: CGRect, _ l: CGFloat) -> CGSize { v ? CGSize(width: l, height: r.height) : CGSize(width: r.width, height: l) }
        func at(_ r: CGRect, _ o: CGFloat) -> CGPoint { v ? CGPoint(x: o, y: r.minY) : CGPoint(x: r.minX, y: o) }
        func rectB(_ r: CGRect, edge e: CGFloat) -> CGRect { CGRect(origin: at(r, e + gap), size: sized(r, hi(r) - e - gap)) }
        let base = last.isNaN ? d.startEdge : last
        let growA = edge > base
        // 최소 크기에 걸린 창이 허락하는 경계 (창마다, 안 걸렸으면 nil)
        let lock = NSLock()
        var stuckA = [CGFloat?](repeating: nil, count: d.a.count), stuckB = [CGFloat?](repeating: nil, count: d.b.count)
        let now = CACurrentMediaTime()
        let estA = d.a.map { paneEstimate(wid: $0.wid, pid: $0.pid, now: now) }
        let estB = d.b.map { paneEstimate(wid: $0.wid, pid: $0.pid, now: now) }
        let maxEst = (estA + estB).compactMap { $0 }.max() ?? 0
        func writeA(_ i: Int, _ s: Side) {
            let t0 = CACurrentMediaTime()
            let la = edge - lo(s.f)
            AX.setSize(s.el, sized(s.f, la))
            if !growA, la < checkBelow, !shrinkCache.isSafe(wid: s.wid, vertical: v, length: la) {
                if let al = AX.size(s.el).map(sizeLen) {
                    if al - la >= 1 {
                        shrinkCache.recordStuck(wid: s.wid, vertical: v, actual: al)
                        lock.lock(); stuckA[i] = lo(s.f) + al; lock.unlock()
                    } else {
                        shrinkCache.recordSuccess(wid: s.wid, vertical: v, length: la)
                    }
                }
            }
            paneTiming.record(wid: s.wid, seconds: CACurrentMediaTime() - t0)
        }
        func writeB(_ i: Int, _ s: Side) {
            let t0 = CACurrentMediaTime()
            let lb = hi(s.f) - edge - gap
            if growA, lb < checkBelow, !shrinkCache.isSafe(wid: s.wid, vertical: v, length: lb) {
                // 아직 확인되지 않은 작은 구간으로 줄어들 때만 크기를 먼저 쓰고 AX.size로 최소 크기 걸림을 확인한다.
                var bl: CGFloat?
                AX.setSize(s.el, sized(s.f, lb))
                if let r = AX.size(s.el).map(sizeLen) {
                    if r - lb >= 1 {
                        bl = r
                        shrinkCache.recordStuck(wid: s.wid, vertical: v, actual: r)
                    } else {
                        shrinkCache.recordSuccess(wid: s.wid, vertical: v, length: lb)
                    }
                }
                AX.setPos(s.el, at(s.f, hi(s.f) - (bl ?? lb)))
                if let bl { lock.lock(); stuckB[i] = hi(s.f) - bl - gap; lock.unlock() }
            } else {
                setRect(s.el, from: rectB(s.f, edge: base), to: rectB(s.f, edge: edge), bounds: d.bounds)
            }
            paneTiming.record(wid: s.wid, seconds: CACurrentMediaTime() - t0)
        }
        let g = DispatchGroup()
        var fastA: [(Int, Side)] = [], fastB: [(Int, Side)] = []
        for (i, s) in d.a.enumerated() {
            if PaneTiming.shouldDeferFastPane(estimate: estA[i], maxEstimate: maxEst) { fastA.append((i, s)) }
            else { g.enter(); wq.async { writeA(i, s); g.leave() } }
        }
        for (i, s) in d.b.enumerated() {
            if PaneTiming.shouldDeferFastPane(estimate: estB[i], maxEstimate: maxEst) { fastB.append((i, s)) }
            else { g.enter(); wq.async { writeB(i, s); g.leave() } }
        }
        g.wait()
        if !fastA.isEmpty || !fastB.isEmpty {
            for (i, s) in fastA { g.enter(); wq.async { writeA(i, s); g.leave() } }
            for (i, s) in fastB { g.enter(); wq.async { writeB(i, s); g.leave() } }
            g.wait()
        }
        // 뒤 창이 최소 크기에 걸렸으면 나머지 창을 거기에 맞춤 (여럿이 걸렸으면 가장 덜 움직인 곳)
        if let real = stuckB.compactMap({ $0 }).min() {
            for s in d.a { g.enter(); wq.async { AX.setSize(s.el, sized(s.f, real - lo(s.f))); g.leave() } }
            for (i, s) in d.b.enumerated() where stuckB[i] != real {
                g.enter(); wq.async {
                    setRect(s.el, from: rectB(s.f, edge: edge), to: rectB(s.f, edge: real), bounds: d.bounds)
                    g.leave()
                }
            }
            g.wait()
            return (real, .hi)
        }
        // 앞 창이 최소 크기에 걸렸으면 나머지 창을 거기에 맞춤
        if let real = stuckA.compactMap({ $0 }).max() {
            for (i, s) in d.a.enumerated() where stuckA[i] != real { g.enter(); wq.async { AX.setSize(s.el, sized(s.f, real - lo(s.f))); g.leave() } }
            for s in d.b {
                g.enter(); wq.async {
                    setRect(s.el, from: rectB(s.f, edge: edge), to: rectB(s.f, edge: real), bounds: d.bounds)
                    g.leave()
                }
            }
            g.wait()
            return (real, .lo)
        }
        return (edge, nil)
    }

    // MARK: 가운데 손잡이 끌기 (네 창)

    private func beginCross(_ c: Cross, at start: CGPoint?) {
        guard let resolved = Divider.resolveSides(c.w) else { NSSound.beep(); return }
        let els = resolved.map(\.el)
        let screen = Geo.screen(for: c.w[0].frame)
        let bounds = Geo.visible(screen)
        let pids = Set(c.w.map(\.pid))
        let startPt = CGPoint(x: c.x.rounded(), y: c.y.rounded())
        xdrag = CrossDrag(els: els, pidList: c.w.map(\.pid), wids: c.w.map(\.wid), f: c.w.map(\.frame), bounds: bounds, pids: pids,
                          startMouse: start ?? Geo.mouseAX(), start: startPt,
                          gapX: c.gapX.rounded(), gapY: c.gapY.rounded())
        syncShownTimer()
        lastPoint = startPt
        pendLock.lock()
        dragGen += 1
        pendingEdge = nil; pendingPoint = nil; stops = Stops()
        pendLock.unlock()
        axQ.async { [weak self] in
            guard let self else { return }
            self.workerPoint = startPt
            self.activeEnhanced = Divider.enhancedOff(pids)
        }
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
        guard let d = xdrag else { return }
        pendLock.lock()
        let gen = dragGen
        pendingPoint = (gen, pt)
        let start = writingGen != gen
        if start { writingGen = gen }
        pendLock.unlock()
        guard start else { return }
        axQ.async { [weak self] in
            guard let self else { return }
            while true {
                self.pendLock.lock()
                guard let item = self.pendingPoint, item.gen == gen else {
                    if self.writingGen == gen { self.writingGen = 0 }
                    self.pendLock.unlock()
                    return
                }
                self.pendingPoint = nil
                self.pendLock.unlock()
                let e = item.pt
                let (real, stop) = Divider.applyCross(e, last: self.workerPoint, d: d)
                self.workerPoint = real
                if let stop {
                    self.pendLock.lock()
                    if self.dragGen == gen { self.stops.tighten(stop) }
                    self.pendLock.unlock()
                }
                if real != e {                        // 최소 크기 때문에 덜 움직였으면 손잡이도 맞춤
                    DispatchQueue.main.async {
                        guard var q = self.cross, self.xdrag != nil else { return }
                        self.lastPoint = real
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
        let now = CACurrentMediaTime()
        let ests = (0..<4).map { paneEstimate(wid: d.wids[$0], pid: d.pidList[$0], now: now) }
        let maxEst = ests.compactMap { $0 }.max() ?? 0
        func writePane(_ i: Int) {
            let t0 = CACurrentMediaTime()
            let el = d.els[i], wid = d.wids[i], from = target(i, last), r = target(i, e)
            if i == 0 { AX.setSize(el, r.size) }   // 왼쪽 위 창은 자리가 안 바뀜
            else { setRect(el, from: from, to: r, bounds: d.bounds) }
            // 아직 통과 기록이 없는 작은 구간으로 줄어들 때만 AX.size(1회 IPC)로 최소 크기에 걸렸는지 확인
            let checkW = r.width < from.width && r.width < checkBelow && !shrinkCache.isSafe(wid: wid, vertical: true, length: r.width)
            let checkH = r.height < from.height && r.height < checkBelow && !shrinkCache.isSafe(wid: wid, vertical: false, length: r.height)
            if checkW || checkH, let a = AX.size(el) {
                let f = d.f[i]
                if checkW {
                    if a.width - r.width >= 1 {
                        shrinkCache.recordStuck(wid: wid, vertical: true, actual: a.width)
                        lock.lock()
                        stuck = true
                        if i % 2 == 1 { stop.hiX = min(stop.hiX, f.maxX - a.width - d.gapX) } else { stop.loX = max(stop.loX, f.minX + a.width) }
                        lock.unlock()
                    } else {
                        shrinkCache.recordSuccess(wid: wid, vertical: true, length: r.width)
                    }
                }
                if checkH {
                    if a.height - r.height >= 1 {
                        shrinkCache.recordStuck(wid: wid, vertical: false, actual: a.height)
                        lock.lock()
                        stuck = true
                        if i >= 2 { stop.hiY = min(stop.hiY, f.maxY - a.height - d.gapY) } else { stop.loY = max(stop.loY, f.minY + a.height) }
                        lock.unlock()
                    } else {
                        shrinkCache.recordSuccess(wid: wid, vertical: false, length: r.height)
                    }
                }
            }
            paneTiming.record(wid: wid, seconds: CACurrentMediaTime() - t0)
        }
        let g = DispatchGroup()
        var fastPanes: [Int] = []
        for i in 0..<4 {
            if PaneTiming.shouldDeferFastPane(estimate: ests[i], maxEstimate: maxEst) { fastPanes.append(i) }
            else { g.enter(); wq.async { writePane(i); g.leave() } }
        }
        g.wait()
        if !fastPanes.isEmpty {
            for i in fastPanes { g.enter(); wq.async { writePane(i); g.leave() } }
            g.wait()
        }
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
        axQ.sync {}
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
        axQ.sync {}
    }

    func endDrag() {
        guard dragging else { return }
        drag = nil; xdrag = nil
        bar.setState(.hover)
        // 메인 스레드를 막지 않고 뒤에서 쓰던 마지막 위치가 끝난 뒤 AXEnhancedUserInterface 복구 + 경계 재탐색
        axQ.async { [weak self] in
            guard let self else { return }
            self.workerLast = .nan
            for app in self.activeEnhanced {
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            self.activeEnhanced = []
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, !self.dragging else { return }
                let (oldP, oldC) = (self.pair, self.cross)
                // CGWindowListCopyWindowInfo 스냅샷만 메인에서 뜨고 O(N²) 경계 계산은 백그라운드 scanQ에서 수행한다.
                let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
                guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return }
                let mouse = Geo.mouseAX()
                let screens = NSScreen.screens.map { ScreenSnap(frame: Geo.toAX($0.frame), visible: Geo.visible($0)) }
                self.scanQ.async { [weak self] in
                    guard let self else { return }
                    self.lastWindowSig = Divider.windowSignature(list)
                    let found = Divider.findAll(from: list, screens: screens, mouse: mouse)
                    DispatchQueue.main.async {
                        guard !self.dragging else { return }
                        self.seams = found.seams
                        self.crosses = found.crosses
                        // 끌던 경계(손잡이)가 옮겨진 자리에 그대로 있으면 이어서 잡고, 없으면 숨김
                        self.pair = oldP.flatMap { o in self.seams.first { $0.vertical == o.vertical && abs($0.seam - o.seam) < 3 && $0.span.overlaps(o.span) } }
                        self.cross = oldC.flatMap { o in self.crosses.first { abs($0.x - o.x) < 3 && abs($0.y - o.y) < 3 } }
                        if let h = self.activeHit {
                            self.place()
                            if !h.insetBy(dx: -14, dy: -14).contains(Geo.mouseAX()) { self.hide() } else { self.syncShownTimer() }
                        } else {
                            self.hide()
                        }
                    }
                }
            }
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
