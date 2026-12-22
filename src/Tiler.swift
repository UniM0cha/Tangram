// 창 배치: 반쪽 / 1/4 / 채우기 / 되돌리기 / 다른 모니터로.
// 모든 앱을 Tangram 이 직접 옮김: 시스템 스프링 곡선(Motion.swift)으로 창을 미끄러뜨리고 정수 픽셀 목표에 정확히 멈춤.
// (macOS 기본 타일링은 화면 폭이 홀수면 도착 뒤 1px 튕기고 끝을 기어가서 쓰지 않음)
import AppKit
import QuartzCore

enum Dir: String { case left, right, up, down }

let debug = ProcessInfo.processInfo.environment["TANGRAM_DEBUG"] != nil
func dlog(_ s: @autoclosure () -> String) { if debug { print(s()) } }

final class Tiler {
    static let shared = Tiler()
    var testApp: String? = nil
    /// 진행 중인 창 애니메이션이 모두 끝났을 때 알림 (중간 바 재탐색 등 외부 연동용)
    var onIdle: (() -> Void)?

    // 연달아 누를 때: 스프링으로 움직이는 도중엔 창 위치가 중간값이라, 0.6초 안의 마지막 목표를 현재 위치로 봄
    private var recent: [(win: AXUIElement, wid: CGWindowID?, target: CGRect, at: Date)] = []
    // 되돌리기용: 처음 배치하기 전 크기 (+ wid 캐시로 클릭 시 AX.windowNumber 조회 생략)
    fileprivate var saved: [(win: AXUIElement, wid: CGWindowID?, frame: CGRect, tiled: CGRect)] = []
    /// 끌면서 원래 크기로 돌리는 중인 창 (손 뗄 때 크기 확인용)
    fileprivate var dragWriter: DragWriter?
    fileprivate var lastDragCheck: CFTimeInterval = 0
    fileprivate var dragTrace: Tracer.Session?
    fileprivate var restoreTarget: (win: AXUIElement, wid: CGWindowID, size: CGSize)?
    fileprivate var dragCandidate: (win: AXUIElement, wid: CGWindowID, start: CGRect, original: CGRect)?
    private let outline = Outline()

    // 창마다 마지막 동작 번호. 늦게 도착한 확인·보정·재시도가 더 새 동작을 덮어쓰지 않게 함 (백그라운드 큐에서도 안전하게 확인)
    private let seqLock = NSLock()
    private var seq = 0
    private var latest: [(win: AXUIElement, seq: Int)] = []
    private func newToken(_ w: AXUIElement) -> Int {
        seqLock.lock(); defer { seqLock.unlock() }
        seq += 1
        latest.removeAll { CFEqual($0.win, w) }
        latest.append((w, seq))
        if latest.count > 60 { latest.removeFirst() }
        return seq
    }
    private func isCurrent(_ w: AXUIElement, _ token: Int) -> Bool {
        seqLock.lock(); defer { seqLock.unlock() }
        return latest.last { CFEqual($0.win, w) }?.seq == token
    }

    private func recentEntry(_ w: AXUIElement) -> (win: AXUIElement, wid: CGWindowID?, target: CGRect, at: Date)? {
        recent.removeAll { Date().timeIntervalSince($0.at) > 0.6 }
        return recent.last { CFEqual($0.win, w) }
    }
    private func recentTarget(_ w: AXUIElement) -> CGRect? { recentEntry(w)?.target }
    private func current(_ t: AX.Target) -> CGRect? { recentTarget(t.win) ?? t.frame ?? AX.frame(t.win) }
    private func savedIndex(_ w: AXUIElement) -> Int? { saved.lastIndex { CFEqual($0.win, w) } }
    /// 배치 전 크기 기억. 이미 우리가 배치해 둔 자리에서 또 옮기는 거면 처음 크기를 그대로 둠
    private func remember(_ w: AXUIElement, wid: CGWindowID?, from: CGRect, to: CGRect) {
        if let i = savedIndex(w) {
            if Geo.same(saved[i].tiled, from, tol: 24) {
                saved[i].tiled = to
                if saved[i].wid == nil { saved[i].wid = wid }
                return
            }
            saved.remove(at: i)
        }
        saved.append((w, wid, from, to))
        if saved.count > 60 { saved.removeFirst() }
    }

    // MARK: 동작

    func snap(_ dir: Dir) {
        guard let t = AX.focused(testApp: testApp), let cur = current(t) else { return }
        let vf = Geo.visible(Geo.screen(for: cur))
        let T: CGFloat = 24
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= T }
        let hw = vf.width / 2, hh = vf.height / 2
        let L = near(cur.minX, vf.minX), R = near(cur.maxX, vf.maxX), Tp = near(cur.minY, vf.minY), B = near(cur.maxY, vf.maxY)
        var col: Character? = nil, row: Character? = nil
        if near(cur.width, hw) && L { col = "L" } else if near(cur.width, hw) && R { col = "R" } else if near(cur.width, vf.width) && L { col = "F" }
        if near(cur.height, hh) && Tp { row = "T" } else if near(cur.height, hh) && B { row = "B" } else if near(cur.height, vf.height) && Tp { row = "F" }

        let vertical = dir == .up || dir == .down
        let want: Character = [Dir.left: "L", .right: "R", .up: "T", .down: "B"][dir]!

        // 좌/우 반쪽에서 같은 쪽(막힌 쪽)을 또 누르면 옆 화면으로 넘김. 넘어간 화면에선 이어지는 쪽 반쪽에 놓음
        // (오른쪽 반 → 다음 화면 왼쪽 반). 끝 화면이면 반대쪽 끝 화면으로 돌아감
        if let c = col, row == "F", c != "F", !vertical, want == c {
            let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
            if screens.count > 1, let i = screens.firstIndex(of: Geo.screen(for: cur)) {
                let n = screens.count, j = ((i + (want == "R" ? 1 : -1)) % n + n) % n
                let v = Geo.visible(screens[j]), half = v.width / 2
                let target = CGRect(x: want == "R" ? v.minX : v.minX + half, y: v.minY, width: half, height: v.height).integral
                go(t, from: cur, to: target)
                return
            }
        }
        var nc: Character, nr: Character
        if let c = col, let r = row, c != "F", r == "F", vertical { nc = c; nr = want }            // 왼/오 반쪽 → 1/4
        else if let c = col, let r = row, c == "F", r != "F", !vertical { nc = want; nr = r }      // 위/아래 반쪽 → 1/4
        else if let c = col, let r = row, c != "F", r != "F" {                                     // 1/4 → 옆 칸, 막힌 쪽이면 그쪽 반쪽으로
            if vertical { if want == r { nc = "F"; nr = r } else { nc = c; nr = want } }            // 예: 오른쪽 위 1/4 에서 ↑ → 위쪽 반
            else if want == c { nc = c; nr = "F" }                                                 // 예: 오른쪽 위 1/4 에서 → → 오른쪽 반
            else { nc = want; nr = r }
        } else if vertical { nc = "F"; nr = want } else { nc = want; nr = "F" }                    // 그 외 → 반쪽

        let target = CGRect(x: nc == "R" ? vf.minX + hw : vf.minX, y: nr == "B" ? vf.minY + hh : vf.minY,
                            width: nc == "F" ? vf.width : hw, height: nr == "F" ? vf.height : hh).integral
        go(t, from: cur, to: target)
    }

    func fill() {
        guard let t = AX.focused(testApp: testApp), let cur = current(t) else { return }
        let vf = Geo.visible(Geo.screen(for: cur))
        go(t, from: cur, to: vf.integral)
    }

    func center() {
        guard let t = AX.focused(testApp: testApp), let cur = current(t) else { return }
        let vf = Geo.visible(Geo.screen(for: cur))
        let w = min(cur.width, vf.width), h = min(cur.height, vf.height)
        go(t, from: cur, to: CGRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h).integral)
    }

    func restore() {
        guard let t = AX.focused(testApp: testApp), let cur = current(t) else { return }
        guard let i = savedIndex(t.win) else { return }   // Tangram 이 옮긴 적 없는 창은 그대로
        let back = saved[i].frame
        saved.remove(at: i)
        go(t, from: cur, to: back, remember: false)
    }

    /// 옆 모니터로 (delta -1 왼쪽, +1 오른쪽). 화면 안에서의 상대 위치·비율을 유지. 끝에서는 반대쪽 끝으로 돌아감
    func moveDisplay(_ delta: Int) {
        guard let t = AX.focused(testApp: testApp), let cur = current(t) else { return }
        let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
        let now = Geo.screen(for: cur)
        // 끝 화면에서 바깥쪽으로 누르면 반대쪽 끝 화면으로 (돌아가며 이동)
        guard screens.count > 1, let i = screens.firstIndex(of: now) else { return }
        let j = ((i + delta) % screens.count + screens.count) % screens.count
        let a = Geo.visible(now), b = Geo.visible(screens[j])
        let w = min(b.width, cur.width * b.width / a.width), h = min(b.height, cur.height * b.height / a.height)
        var x = b.minX + (cur.minX - a.minX) * b.width / a.width
        var y = b.minY + (cur.minY - a.minY) * b.height / a.height
        x = min(max(x, b.minX), b.maxX - w); y = min(max(y, b.minY), b.maxY - h)
        go(t, from: cur, to: CGRect(x: x, y: y, width: w, height: h).integral, remember: false)
    }

    // MARK: 실행

    /// 창별로 독립된 진행 중 애니메이션 상태. 여러 창을 연달아 배치해도 서로 끊지 않고 동시에 미끄러진다.
    private final class ActiveMotion {
        let win: AXUIElement
        var wid: CGWindowID?
        let pid: pid_t
        var token: Int
        let motion: SpringMotion
        var writer: AXWriter
        var history: Retarget

        init(win: AXUIElement, wid: CGWindowID?, pid: pid_t, token: Int, motion: SpringMotion, writer: AXWriter, history: Retarget) {
            self.win = win; self.wid = wid; self.pid = pid; self.token = token
            self.motion = motion; self.writer = writer; self.history = history
        }
    }

    private var activeMotions: [ActiveMotion] = []
    private let timingCache = WriteTimingCache(capacity: 64)
    /// 크기 단독 리사이즈(Left→Fill·1/4·끌기 복원 등) 전용 쓰기 시간 캐시.
    /// 위치+크기 동시 쓰기(timingCache)와 분리해 빠른 단독 setSize가 무거운 dual 쓰기 추정치를 낮추지 않게 한다.
    private let sizeTimingCache = WriteTimingCache(capacity: 64)
    private let bundleLock = NSLock()
    private var bundleIDs: [pid_t: String] = [:]
    private var termObserver: NSObjectProtocol?

    var isAnimating: Bool { !activeMotions.isEmpty }

    private func activeMotion(for w: AXUIElement) -> ActiveMotion? {
        activeMotions.last { CFEqual($0.win, w) }
    }

    private func timingKey(for pid: pid_t) -> String {
        bundleLock.lock()
        if let cached = bundleIDs[pid] {
            bundleLock.unlock()
            return cached
        }
        bundleLock.unlock()

        let key = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid:\(pid)"
        bundleLock.lock()
        if bundleIDs.count >= 64 {
            bundleIDs = bundleIDs.filter { k, _ in kill(k, 0) == 0 || errno != ESRCH }
            if bundleIDs.count >= 64 { bundleIDs.removeAll() }
        }
        bundleIDs[pid] = key
        bundleLock.unlock()
        return key
    }

    func timing(for pid: pid_t) -> WriteTiming {
        timingCache.timing(forKey: timingKey(for: pid))
    }

    func sizeTiming(for pid: pid_t) -> WriteTiming {
        sizeTimingCache.timing(forKey: timingKey(for: pid))
    }

    /// 종료된 앱의 PID 캐시를 즉시 비워 OS가 같은 PID를 재사용할 때 번들 ID가 섞이지 않게 한다.
    private func observeAppTermination() {
        guard termObserver == nil else { return }
        termObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil
        ) { [weak self] n in
            guard let self, let ra = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.bundleLock.lock()
            self.bundleIDs.removeValue(forKey: ra.processIdentifier)
            self.bundleLock.unlock()
        }
    }

    /// 연속 입력 중에는 진행 중인 애니메이션의 최신 목표 프레임을 우선 사용해
    /// 아직 WindowServer에 반영되기 직전인 이전 프레임으로 1프레임 되돌아가는 역점프를 막는다.
    private func liveFrame(_ t: AX.Target, fallback from: CGRect, recentHit: (win: AXUIElement, wid: CGWindowID?, target: CGRect, at: Date)?) -> (frame: CGRect, wid: CGWindowID?) {
        let active = activeMotion(for: t.win)
        let cachedWID = active?.wid ?? recentHit?.wid ?? AX.windowNumber(t.win)
        if recentHit == nil && active == nil {
            return (from, cachedWID)
        }
        if let last = active?.history.lastRect {
            return (SpringMotion.pixelAlign(last), cachedWID)
        }
        if let wid = cachedWID, let ws = WS.frame(wid) {
            return (ws, wid)
        }
        return (t.frame ?? AX.frame(t.win) ?? from, cachedWID)
    }

    @discardableResult
    private func go(_ t: AX.Target, from: CGRect, to: CGRect, remember rem: Bool = true) -> Int? {
        if Geo.same(from, to, tol: 2) { return nil }
        let prevRecent = recentEntry(t.win)
        let (actual, wid) = liveFrame(t, fallback: from, recentHit: prevRecent)
        if rem { remember(t.win, wid: wid, from: from, to: to) }
        else if let i = savedIndex(t.win) {
            saved[i].tiled = to
            if saved[i].wid == nil { saved[i].wid = wid }
        }
        recent.append((t.win, wid, to, Date()))
        let token = newToken(t.win)
        if Tracer.enabled {
            let appName = NSRunningApplication(processIdentifier: t.pid)?.localizedName ?? "?"
            let traceWID = wid ?? WS.windowID(pid: t.pid, frame: actual)
            Tracer.shared.record(wid: traceWID, label: "\(appName) \(Prefs.liveMove ? "live" : "outline")", to: to)
        }
        animateMove(t, from: actual, to: to, wid: wid, token: token)
        return token
    }

    private func animateMove(_ t: AX.Target, from: CGRect, to: CGRect, wid: CGWindowID?, token: Int) {
        dlog("direct move to \(to)")
        let ms = Prefs.animMs
        guard ms > 0 else { place(t, to, token: token); return }
        if Prefs.liveMove { live(t, from: from, to: to, wid: wid, token: token); return }
        outline.slide(from: from, to: to) { [self] in
            if isCurrent(t.win, token) { place(t, to, token: token) }
        }
    }

    private func live(_ t: AX.Target, from: CGRect, to: CGRect, wid: CGWindowID?, token: Int) {
        AX.setTimeout(t.win, AX.liveTimeout)
        AX.setTimeout(t.app, AX.lookupTimeout)

        let resize = !(abs(from.width - to.width) < 1 && abs(from.height - to.height) < 1)
        let screen = Geo.screen(for: from)
        let bounds = screen == Geo.screen(for: to) ? Geo.visible(screen) : nil
        let alignWrites = bounds != nil && resize && from.origin != to.origin
        let paceWrites = resize
        let timing = alignWrites ? self.timing(for: t.pid) : self.sizeTiming(for: t.pid)

        let existing = activeMotion(for: t.win)
        let inheritedVelocity = existing?.history.edgeVelocity() ?? .zero
        // 같은 창에 새 목표가 들어오면 이전 writer의 미전송 프레임만 취소해 큐 정체를 막는다.
        existing?.writer.cancel()

        // AXEnhancedUserInterface 해제를 해당 PID 시리얼 큐에 먼저 쌓아 두어,
        // 이전 동작의 done 콜백이 release를 쌓더라도 중간에 다시 켜지지 않게 한다.
        AXWriter.acquireEnhancedOff(pid: t.pid, app: t.app)

        let spec = SpringMotion.currentSpec()
        let rectSpring = RectSpring(from: from, to: to, velocity: inheritedVelocity, spring: spec.spring, duration: spec.duration, end: spec.end, bounds: bounds)

        let writer = AXWriter(pid: t.pid, win: t.win, from: from, resize: resize, bounds: bounds, alignWrites: alignWrites)
        let tr = Tracer.session("배치 \(NSRunningApplication(processIdentifier: t.pid)?.localizedName ?? "?") \(Geo.short(from)) → \(Geo.short(to))")
        writer.trace = tr
        writer.timing = timing

        var freshHistory = Retarget()
        freshHistory.record(from, at: 0)

        let entry: ActiveMotion
        if let existing {
            existing.wid = wid ?? existing.wid
            existing.token = token
            existing.writer = writer
            existing.history = freshHistory
            entry = existing
        } else {
            entry = ActiveMotion(win: t.win, wid: wid, pid: t.pid, token: token, motion: SpringMotion(), writer: writer, history: freshHistory)
            activeMotions.append(entry)
        }

        let motion = entry.motion
        motion.run(screen: screen, alignWrites: alignWrites, paceWrites: paceWrites, timing: timing, isBusy: { writer.isBusy }, step: { [self] p in
            guard isCurrent(t.win, token) else { return }
            let isFinal = p >= 1 && motion.elapsed >= motion.end
            let frame = isFinal ? to : rectSpring.frame(at: motion.elapsed)
            entry.history.record(frame, at: motion.elapsed)
            let r = isFinal ? to : SpringMotion.pixelAlign(frame)
            tr?.frame(String(format: "p %.3f ", p) + Geo.short(r), ax: 0)
            writer.submit(r)
        }, done: { [self] completed in
            if entry.token == token {
                activeMotions.removeAll { $0 === entry }
            }
            let current = isCurrent(t.win, token)
            if !completed && !current {
                // 같은 창에 새 동작이 이미 시작됐으므로 추가 AX 검증 없이 즉시 정리한다.
                tr?.end("(다른 동작에 밀림)")
                AXWriter.releaseEnhancedOff(pid: t.pid, app: t.app)
                return
            }
            // 보내 둔 값이 다 들어간 뒤 해당 PID 큐에서 마무리 검증·보정하고 AXEnhancedUserInterface를 복구한다.
            writer.finishAndSettle(to: to, app: t.app, isCurrent: { [self] in isCurrent(t.win, token) }) { [self] in
                tr?.end(isCurrent(t.win, token) ? "" : "(다른 동작에 밀림)")
                AXWriter.releaseEnhancedOff(pid: t.pid, app: t.app)
                if isCurrent(t.win, token) {
                    scheduleRetryPlace(t, to: to, token: token)
                }
                if activeMotions.isEmpty {
                    onIdle?()
                }
            }
        })
    }

    /// 즉시 배치(ms == 0) 또는 Outline 모드 마무리: 메인 스레드를 막지 않고 해당 PID 큐에서 적용한다.
    private func place(_ t: AX.Target, _ to: CGRect, token: Int) {
        AXWriter.placeAsync(pid: t.pid, win: t.win, app: t.app, to: to) { [self] in isCurrent(t.win, token) }
        scheduleRetryPlace(t, to: to, token: token)
        if activeMotions.isEmpty { onIdle?() }
    }

    /// 앱이 늦게 반응해서(자바 앱 첫 호출 등) 안 맞으면 0.12초 뒤 해당 PID 큐에서 한 번 더 맞춘다.
    private func scheduleRetryPlace(_ t: AX.Target, to: CGRect, token: Int) {
        AXWriter.verifyAndRetry(pid: t.pid, win: t.win, app: t.app, to: to, after: 0.12) { [self] in isCurrent(t.win, token) }
    }
}

/// 직접 옮길 때 쓰는 테두리: 반투명 테두리가 원래 자리 → 목표로 미끄러진 뒤 실제 창을 옮기고 흐려지며 사라짐
final class Outline {
    private let panel: NSPanel
    private var generation = 0

    init() {
        panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.ignoresMouseEvents = true; panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        let box = NSView(frame: panel.contentView!.bounds)
        box.autoresizingMask = [.width, .height]; box.wantsLayer = true
        box.layer?.cornerRadius = 12; box.layer?.borderWidth = 3
        box.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        box.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
        panel.contentView!.addSubview(box)
    }

    private let motion = SpringMotion()

    func slide(from: CGRect, to: CGRect, then done: @escaping () -> Void) {
        generation += 1; let gen = generation
        panel.alphaValue = 1
        panel.setFrame(Geo.toCocoa(from), display: false)
        panel.orderFrontRegardless()
        motion.run(screen: Geo.screen(for: from), step: { [self] p in
            panel.setFrame(Geo.toCocoa(SpringMotion.lerpPixel(from, to, p)), display: false)
        }, done: { [self] in
            done()
            guard gen == generation else { return }
            NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.08; panel.animator().alphaValue = 0 },
                                                 completionHandler: { [self] in if gen == generation { panel.orderOut(nil) } })
        })
    }
}

/// 움직이는 동안 창에 위치·크기를 보내는 일을 메인 스레드 밖에서 함.
/// PID별 직렬 큐로 격리해 느린 앱(Chrome·IntelliJ)이 다른 빠른 앱의 움직임을 막지 않게 하고,
/// isBusy 신호로 백프레셔 중 비정렬 쓰기를 방지한다.
final class AXWriter {
    private final class PIDSlot {
        let queue: DispatchQueue
        // 아래 두 필드는 이 slot.queue 전용(단일 스레드 접근)
        var enhancedCount = 0
        var enhancedWasOn = false
        init(pid: pid_t) {
            queue = DispatchQueue(label: "tangram.axwriter.\(pid)", qos: .userInteractive)
        }
    }

    private static let slotsLock = NSLock()
    private static var slots: [pid_t: PIDSlot] = [:]
    /// .parallel 쓰기 시 서로 다른 앱의 동시 애니메이션이 서로 막지 않도록 동시 보조 큐 사용.
    private static let posQueue = DispatchQueue(label: "tangram.axwriter.pos", qos: .userInteractive, attributes: .concurrent)

    private static func slot(for pid: pid_t) -> PIDSlot {
        slotsLock.lock(); defer { slotsLock.unlock() }
        if let existing = slots[pid] { return existing }
        if slots.count >= 32 {
            // 종료된 프로세스 슬롯만 정리해 메모리를 일정하게 유지한다.
            slots = slots.filter { key, _ in kill(key, 0) == 0 || errno != ESRCH }
        }
        let created = PIDSlot(pid: pid)
        slots[pid] = created
        return created
    }

    static func acquireEnhancedOff(pid: pid_t, app: AXUIElement) {
        let s = slot(for: pid)
        s.queue.async {
            if s.enhancedCount > 0 { s.enhancedCount += 1; return }
            let on = AX.attr(app, "AXEnhancedUserInterface") as? Bool ?? false
            if on { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
            s.enhancedCount = 1
            s.enhancedWasOn = on
        }
    }

    static func releaseEnhancedOff(pid: pid_t, app: AXUIElement) {
        let s = slot(for: pid)
        s.queue.async {
            guard s.enhancedCount > 0 else { return }
            s.enhancedCount -= 1
            guard s.enhancedCount == 0 else { return }
            if s.enhancedWasOn {
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                s.enhancedWasOn = false
            }
        }
    }

    static func placeAsync(pid: pid_t, win: AXUIElement, app: AXUIElement, to: CGRect, isCurrent: @escaping () -> Bool) {
        slot(for: pid).queue.async {
            guard isCurrent() else { return }
            AX.setTimeout(win, AX.lookupTimeout)
            AX.withEnhancedOff(app) { AX.setFrame(win, to) }
        }
    }

    static func verifyAndRetry(pid: pid_t, win: AXUIElement, app: AXUIElement, to: CGRect, after delay: Double, isCurrent: @escaping () -> Bool) {
        slot(for: pid).queue.asyncAfter(deadline: .now() + delay) {
            guard isCurrent() else { return }
            AX.setTimeout(win, AX.lookupTimeout)
            guard let frame = AX.frame(win), !Geo.same(frame, to, tol: 2) else { return }
            dlog("retry place, got \(frame)")
            AX.withEnhancedOff(app) { AX.setFrame(win, to) }
        }
    }

    private let pidSlot: PIDSlot
    private let lock = NSLock()
    private var pending: CGRect?
    private var busy = false
    private var cancelled = false
    private var last: CGRect
    private let win: AXUIElement
    private let resize: Bool
    private let alignWrites: Bool
    var timing: WriteTiming?
    var trace: Tracer.Session?
    private let bounds: CGRect?

    /// 현재 AX 쓰기가 진행 중이면 true. FrameClock 백프레셔 건너뛰기에 사용한다.
    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return busy
    }

    init(pid: pid_t, win: AXUIElement, from: CGRect, resize: Bool, bounds: CGRect?, alignWrites: Bool) {
        self.pidSlot = Self.slot(for: pid)
        self.win = win
        self.last = from
        self.resize = resize
        self.bounds = bounds
        self.alignWrites = alignWrites
    }

    func submit(_ r: CGRect) {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        pending = r
        let start = !busy
        if start { busy = true }
        lock.unlock()
        if start { pidSlot.queue.async { self.drain() } }
    }

    /// 연속 입력으로 이 writer가 대체될 때 아직 안 보낸 대기 프레임을 즉시 버린다.
    func cancel() {
        lock.lock()
        cancelled = true
        pending = nil
        lock.unlock()
    }

    private func drain() {
        while true {
            lock.lock()
            if cancelled { pending = nil; busy = false; lock.unlock(); return }
            guard let r = pending else { busy = false; lock.unlock(); return }
            pending = nil
            lock.unlock()
            if r == last { continue }
            let move = r.origin != last.origin
            let size = resize && r.size != last.size
            let ms = Tracer.ms {
                guard move else {
                    if size { AX.setSize(win, r.size) }
                    return
                }
                guard size else { AX.setPos(win, r.origin); return }
                switch FrameOrder.plan(from: last, to: r, bounds: bounds, allowParallel: alignWrites) {
                case .parallel:
                    // 어느 쪽이 먼저 적용돼도 화면 안에 남을 때만 보조 큐로 동시에 보낸다.
                    // 두 요청 모두 끝나야 다음 프레임을 쓰거나 마무리를 실행한다.
                    let group = DispatchGroup()
                    AXWriter.posQueue.async(group: group) { [win] in
                        AX.setPos(win, r.origin)
                    }
                    AX.setSize(win, r.size)
                    group.wait()
                case .moveFirst:
                    AX.setPos(win, r.origin)
                    AX.setSize(win, r.size)
                case .resizeFirst:
                    AX.setSize(win, r.size)
                    AX.setPos(win, r.origin)
                case .via(let point):
                    AX.setPos(win, point)
                    AX.setSize(win, r.size)
                    AX.setPos(win, r.origin)
                }
            }
            if let tr = trace { DispatchQueue.main.async { tr.note(String(format: "  앱에 씀 %5.1fms ", ms) + Geo.short(r) + (ms > 8 ? "  ← 느림" : "")) } }
            let significantResize = abs(r.width - last.width) >= 16 || abs(r.height - last.height) >= 16
            if size && (significantResize || ms >= 6) {
                if alignWrites && move { timing?.record(seconds: ms / 1000) }
                else if !alignWrites { timing?.record(seconds: ms / 1000) }
            }
            last = r
        }
    }

    /// 지금까지 보낸 값이 다 처리된 뒤 목표 좌표 일치 여부를 해당 PID 큐에서 확인하고, 어긋나면 바로 맞춘다.
    func finishAndSettle(to: CGRect, app: AXUIElement, isCurrent: @escaping () -> Bool, done: @escaping () -> Void) {
        pidSlot.queue.async { [win] in
            if isCurrent() {
                AX.setTimeout(win, AX.lookupTimeout)
                let applied = AX.frame(win)
                if applied != to {
                    AX.setFrame(win, to)
                }
            }
            DispatchQueue.main.async(execute: done)
        }
    }
}

// MARK: 끌어서 옮기면 원래 크기로
// Tangram 으로 배치해 둔 창을 끌기 시작하면, 끄는 동안 macOS 기본(fn+Ctrl 타일)처럼 커서를 중심으로 원래 크기로 부드럽게 돌아감.
// 끄는 동안 macOS 는 마우스가 움직인 만큼 창을 조금씩 옮김(상대 이동). 그래서 위치를 절대값으로 덮어쓰면 둘이 싸워 버벅임(0.3.8).
// → 매 프레임 크기만 바꾸고 위치는 macOS 끌기에 맡김. 크기를 줄여도 왼쪽 위가 그대로라 잡은 자리(제목 막대)가 커서 밑에 남음.
//   잡은 자리가 줄어든 창 밖으로 나갈 때만(오른쪽 끝을 잡았을 때) 그만큼만 옮김.
//   앱에 쓰는 일은 메인 스레드 밖에서 (Finder 는 크기+위치 한 번에 20ms 넘게 걸려서 메인에서 하면 프레임이 밀리고 흔들렸음 — 기록으로 확인)
extension Tiler {
    static let dragMotionShared = SpringMotion()

    func startDragRestore() {
        observeAppTermination()
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
            guard let self, Prefs.restoreOnDrag else { return }
            switch e.type {
            case .leftMouseDown: self.dragBegan()
            case .leftMouseDragged:
                self.dragMoved()
            default:
                self.dragCandidate = nil; self.dragReleased()
            }
        }
    }

    /// 누른 자리가 Tangram 이 배치해 둔 창(맨 앞)인지 확인하고 후보로 잡아 둠. 캐시된 wid로 AX 호출을 최소화한다.
    private func dragBegan() {
        dragCandidate = nil
        lastDragCheck = 0   // 첫 끌기 이벤트는 지연 없이 즉시 검사
        let m = Geo.mouseAX()
        guard saved.contains(where: { $0.tiled.insetBy(dx: -2, dy: -2).contains(m) }) else { return }
        // 누른 자리의 맨 앞 일반 창
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let top = list.first(where: { d in
                  (d[kCGWindowLayer as String] as? Int) == 0 &&
                  ((d[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }?.contains(m) ?? false)
              }),
              let bd = top[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd),
              let n = top[kCGWindowNumber as String] as? Int else { return }
        let targetWID = CGWindowID(n)
        // 캐시된 wid를 우선 비교하고, 없을 때만 AX.windowNumber 폴백
        let idx = saved.lastIndex(where: { $0.wid == targetWID })
            ?? saved.lastIndex(where: { $0.wid == nil && AX.windowNumber($0.win) == targetWID })
        guard let i = idx, Geo.same(f, saved[i].tiled, tol: 24) else { return }   // 아직 배치한 자리 그대로일 때만
        saved[i].wid = targetWID
        dragCandidate = (saved[i].win, targetWID, f, saved[i].frame)
    }

    /// 끄는 중: 크기는 그대로인데 위치가 움직이기 시작하면(= 창 옮기기, 가장자리로 크기 조절이 아님) 바로 원래 크기로 줄이기 시작
    private func dragMoved() {
        guard let c = dragCandidate else { return }
        // 첫 끌기는 즉시 확인하고, 이후 아직 안 움직였을 때만 12ms 간격으로 쓰로틀한다.
        let now = CACurrentMediaTime()
        if lastDragCheck > 0, now - lastDragCheck < 0.012 { return }
        lastDragCheck = now
        guard let f = WS.frame(c.wid) else { return }
        let moved = abs(f.minX - c.start.minX) > 2 || abs(f.minY - c.start.minY) > 2
        let sameSize = abs(f.width - c.start.width) < 2 && abs(f.height - c.start.height) < 2
        if !sameSize { dragCandidate = nil; return }            // 가장자리를 끌어 크기 조절 중 → 건드리지 않음
        guard moved else { return }
        dragCandidate = nil
        let m = Geo.mouseAX()
        if let i = saved.lastIndex(where: { CFEqual($0.win, c.win) }) { saved.remove(at: i) }
        var pid: pid_t = 0
        AXUIElementGetPid(c.win, &pid)
        let app = AXUIElementCreateApplication(pid)
        AX.setTimeout(c.win, AX.liveTimeout)
        AX.setTimeout(app, AX.lookupTimeout)
        let from = f.size, to = c.original.size
        let grabX = m.x - f.minX, grabY = m.y - f.minY           // 창 왼쪽 위에서 커서까지 (제목 막대에서 잡은 자리)
        restoreTarget = (c.win, c.wid, to)
        dlog("drag restore start \(from) → \(to)")
        let tr = Tracer.session(String(format: "끌기 복원 %@ %.0fx%.0f → %.0fx%.0f 잡은 자리 %.0f,%.0f",
                                       NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?", from.width, from.height, to.width, to.height, grabX, grabY))
        dragTrace = tr
        let timing = self.timing(for: pid)
        let sizeTiming = self.sizeTiming(for: pid)
        let writer = DragWriter(win: c.win, wid: c.wid, from: from, grabX: grabX, grabY: grabY, timing: timing, sizeTiming: sizeTiming, trace: tr)
        dragWriter = writer

        if Prefs.animMs <= 0 { writer.submit(to); return }
        writer.setEnhancedOff(app)
        // 끌기 복원은 크기(AX.setSize) 단독 쓰기라 위상 지연(alignWrites) 없이 paceWrites로
        // vsync 앵커링·백프레셔·무거운 앱 stride 분주만 적용한다.
        Tiler.dragMotionShared.run(screen: Geo.screen(for: f), paceWrites: true, timing: sizeTiming, isBusy: { writer.isBusy }, step: { p in
            let k = CGFloat(p)
            writer.submit(CGSize(width: (from.width + (to.width - from.width) * k).rounded(),
                                 height: (from.height + (to.height - from.height) * k).rounded()))
        }, done: { [self] in
            writer.finish(restoreEnhanced: app) { [self] in
                dragTrace?.note("스프링 끝")
            }
        })
    }

    /// 손을 뗐을 때: 혹시 크기가 덜 맞았으면 그 자리에서 크기만 맞춤.
    /// 단 지금 크기가 우리가 마지막으로 쓴 크기와 다르면 다른 쪽(macOS 끝 타일·채우기, 앱 자체)이 바꾼 것이니 그대로 둠
    private func dragReleased() {
        guard let r = restoreTarget else { return }
        restoreTarget = nil
        let tr = dragTrace, writer = dragWriter; dragTrace = nil; dragWriter = nil
        writer?.released = true
        tr?.note("손 뗌")
        func near(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2 }
        func fix(_ n: Int) {
            guard let f = WS.frame(r.wid) else { tr?.end("(창 못 찾음)"); return }
            if near(f.size, r.size) { tr?.end("최종 " + Geo.short(f)); return }
            if let w = writer, !near(f.size, w.lastWritten) { tr?.end("다른 쪽이 크기를 바꿔서 그대로 둠 " + Geo.short(f)); return }
            dlog("release fix \(n) got \(f.size)")
            tr?.note("크기 다시 맞춤 \(n): " + Geo.short(f))
            if n >= 3 { tr?.end("(크기 못 맞춤)") }
            DragWriter.setSizeAsync(r.win, r.size)
            if n < 3 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { fix(n + 1) } }
        }
        // 스프링이 아직 도는 중이면 끝난 뒤 확인
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, Prefs.animMs / 1000 + 0.05)) { fix(0) }
    }
}

/// 끄는 동안 크기를 앱에 보내는 일: 메인 스레드 밖, 가장 최신 값만.
/// 위치는 잡은 자리가 줄어든 창 안에 있으면 안 건드림 (macOS 끌기와 싸우지 않게).
final class DragWriter {
    private static let queue = DispatchQueue(label: "tangram.dragwriter", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: CGSize?
    private var busy = false
    private var last: CGSize
    private var _released = false
    private var enhancedWasOn = false
    /// 손을 뗐으면 위치는 더 안 씀 (남은 프레임 동안 창이 커서를 따라가지 않게). 크기는 끝까지 씀
    var released: Bool { get { lock.lock(); defer { lock.unlock() }; return _released } set { lock.lock(); _released = newValue; lock.unlock() } }
    /// 마지막으로 앱에 쓴 크기 (손 뗌 보정이 "우리가 쓴 값 그대로인지" 볼 때)
    var lastWritten: CGSize { lock.lock(); defer { lock.unlock() }; return last }
    var isBusy: Bool { lock.lock(); defer { lock.unlock() }; return busy }
    private let win: AXUIElement, wid: CGWindowID
    private let grabX: CGFloat, grabY: CGFloat
    private let timing: WriteTiming?
    private let sizeTiming: WriteTiming?
    private let trace: Tracer.Session?
    static let margin: CGFloat = 40       // 커서가 창 오른쪽 끝에서 이만큼은 안쪽에 있게

    init(win: AXUIElement, wid: CGWindowID, from: CGSize, grabX: CGFloat, grabY: CGFloat, timing: WriteTiming?, sizeTiming: WriteTiming? = nil, trace: Tracer.Session?) {
        self.win = win; self.wid = wid; last = from; self.grabX = grabX; self.grabY = grabY; self.timing = timing; self.sizeTiming = sizeTiming; self.trace = trace
    }

    func setEnhancedOff(_ app: AXUIElement) {
        DragWriter.queue.async {
            let on = AX.attr(app, "AXEnhancedUserInterface") as? Bool ?? false
            self.enhancedWasOn = on
            if on { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        }
    }

    static func setSizeAsync(_ win: AXUIElement, _ s: CGSize) {
        queue.async { AX.setSize(win, s) }
    }

    func submit(_ s: CGSize) {
        lock.lock(); pending = s; let start = !busy; if start { busy = true }; lock.unlock()
        if start { DragWriter.queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let s = pending else { busy = false; lock.unlock(); return }
            pending = nil; lock.unlock()
            lock.lock(); let same = s == last, rel = _released; lock.unlock()
            if same { continue }
            // 잡은 자리가 창 밖으로 나가면 그만큼만 옮김 (커서 위치는 이벤트에서 바로 읽음 — 스레드 상관없음)
            let gx = min(grabX, s.width - DragWriter.margin)
            var moved: CGPoint?
            let ms = Tracer.ms {
                if !rel, gx < grabX - 0.5, let m = CGEvent(source: nil)?.location {
                    let p = CGPoint(x: (m.x - gx).rounded(), y: (m.y - grabY).rounded())
                    AX.setSize(win, s); AX.setPos(win, p); moved = p
                } else { AX.setSize(win, s) }
            }
            let significantResize = abs(s.width - last.width) >= 16 || abs(s.height - last.height) >= 16
            if moved != nil {
                if significantResize || ms >= 6 { timing?.record(seconds: ms / 1000) }
            } else if significantResize || ms >= 6 {
                sizeTiming?.record(seconds: ms / 1000)
            }
            lock.lock(); last = s; lock.unlock()
            if let tr = trace {
                let m = CGEvent(source: nil)?.location ?? .zero
                DispatchQueue.main.async { [wid] in
                    let f = WS.frame(wid) ?? .zero
                    let what = String(format: "크기 %.0fx%.0f%@ 실제 %@ 커서-창 %.0f,%.0f", s.width, s.height,
                                      moved.map { String(format: " 위치 %.0f,%.0f", $0.x, $0.y) } ?? "", Geo.short(f), m.x - f.minX, m.y - f.minY)
                    tr.frame(what, ax: ms)
                }
            }
        }
    }

    func finish(restoreEnhanced app: AXUIElement, _ done: @escaping () -> Void) {
        DragWriter.queue.async {
            if self.enhancedWasOn {
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                self.enhancedWasOn = false
            }
            DispatchQueue.main.async(execute: done)
        }
    }
}
