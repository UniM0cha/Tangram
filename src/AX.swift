// 접근성(AX) API 도우미 + 좌표 변환.
// AX 좌표: 주 화면 왼쪽 위가 원점, 아래로 갈수록 y 증가.  NSScreen 좌표: 왼쪽 아래 원점.
import AppKit
import ApplicationServices

enum Geo {
    private static let screenLock = NSLock()
    private static var cachedH0: CGFloat?
    private static let screenObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
    ) { _ in
        invalidateScreenCache()
    }

    static func invalidateScreenCache() {
        screenLock.lock(); cachedH0 = nil; screenLock.unlock()
    }

    static func short(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))" }
    /// 주 화면 높이 캐시: 120Hz mouseMoved 등에서 매번 NSScreen.screens 배열을 새로 만들지 않는다.
    static var H0: CGFloat {
        _ = screenObserver
        screenLock.lock()
        if let h = cachedH0 { screenLock.unlock(); return h }
        screenLock.unlock()
        let h = NSScreen.screens.first?.frame.height ?? 0
        if h > 0 {
            screenLock.lock(); cachedH0 = h; screenLock.unlock()
        }
        return h
    }
    static func toAX(_ r: NSRect) -> CGRect { CGRect(x: r.minX, y: H0 - r.maxY, width: r.width, height: r.height) }
    static func toCocoa(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: H0 - r.maxY, width: r.width, height: r.height) }
    static func mouseAX() -> CGPoint { let p = NSEvent.mouseLocation; return CGPoint(x: p.x, y: H0 - p.y) }
    static func area(_ r: CGRect) -> CGFloat { r.isNull || r.isEmpty ? 0 : r.width * r.height }
    /// 창이 속한 화면: 가운데 점이 들어 있는 화면, 없으면 가장 많이 겹치는 화면
    static func screen(for r: CGRect) -> NSScreen {
        let c = CGPoint(x: r.midX, y: r.midY)
        if let s = NSScreen.screens.first(where: { toAX($0.frame).contains(c) }) { return s }
        return NSScreen.screens.max { area(toAX($0.frame).intersection(r)) < area(toAX($1.frame).intersection(r)) } ?? NSScreen.screens[0]
    }
    /// Dock·메뉴 막대를 뺀 영역(AX 좌표)
    static func visible(_ s: NSScreen) -> CGRect { toAX(s.visibleFrame) }
    static func same(_ a: CGRect, _ b: CGRect, tol: CGFloat = 3) -> Bool {
        abs(a.minX - b.minX) <= tol && abs(a.minY - b.minY) <= tol && abs(a.width - b.width) <= tol && abs(a.height - b.height) <= tol
    }
}

/// AX 창 → 창 번호 (비공개 함수, 읽기만). 여러 창 관리 앱이 쓰는 것
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ el: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

enum AX {
    /// 응답 없는 앱이 기본 타임아웃(6초) 동안 Tangram을 멈추지 않도록 짧은 제한을 건다.
    static let lookupTimeout: Float = 0.5
    static let liveTimeout: Float = 0.25

    static func setTimeout(_ e: AXUIElement, _ seconds: Float) {
        AXUIElementSetMessagingTimeout(e, seconds)
    }

    static func windowNumber(_ w: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        return _AXUIElementGetWindow(w, &wid) == .success && wid != 0 ? wid : nil
    }
    static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    /// 여러 AX 속성을 단 1회 Mach IPC로 일괄 조회한다. 오류 센티널(AXValue .axError)은 nil로 걸러낸다.
    static func copyMultiple(_ e: AXUIElement, _ attrs: [String]) -> [CFTypeRef?]? {
        var arr: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &arr) == .success,
              let list = arr as? [AnyObject], list.count == attrs.count else { return nil }
        return list.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    static func title(_ e: AXUIElement) -> String { (attr(e, kAXTitleAttribute) as? String ?? "").precomposedStringWithCanonicalMapping }
    static func enabled(_ e: AXUIElement) -> Bool { attr(e, kAXEnabledAttribute) as? Bool ?? true }

    private static func decodePoint(_ v: CFTypeRef?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .cgPoint else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    private static func decodeSize(_ v: CFTypeRef?) -> CGSize? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .cgSize else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    static func size(_ w: AXUIElement) -> CGSize? {
        decodeSize(attr(w, kAXSizeAttribute))
    }
    /// 위치와 크기를 단 1회 IPC로 함께 읽는다.
    static func frame(_ w: AXUIElement) -> CGRect? {
        if let vals = copyMultiple(w, [kAXPositionAttribute, kAXSizeAttribute]),
           let p = decodePoint(vals[0]), let s = decodeSize(vals[1]) {
            return CGRect(origin: p, size: s)
        }
        guard let p = decodePoint(attr(w, kAXPositionAttribute)),
              let s = decodeSize(attr(w, kAXSizeAttribute)) else { return nil }
        return CGRect(origin: p, size: s)
    }
    static func setPos(_ w: AXUIElement, _ p: CGPoint) {
        var q = p; AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &q)!)
    }
    static func setSize(_ w: AXUIElement, _ s: CGSize) {
        var q = s; AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &q)!)
    }
    /// 크기→위치→크기 순서로 맞추고, 안 맞으면 한 번 더.
    /// (먼저 옮기면 큰 창이 화면 밖으로 걸려 크기가 잘리고, 먼저 키우면 화면 끝에서 잘림 → 크기를 앞뒤로 두 번)
    static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        setSize(w, r.size); setPos(w, r.origin); setSize(w, r.size)
        if let f = frame(w), !Geo.same(f, r, tol: 2) { setPos(w, r.origin); setSize(w, r.size); setPos(w, r.origin) }
    }

    /// 크롬·일렉트론 앱은 AXEnhancedUserInterface 가 켜져 있으면 창 이동이 느려짐 → 잠깐 끄고 되돌림
    static func withEnhancedOff(_ app: AXUIElement, _ body: () -> Void) {
        let on = attr(app, "AXEnhancedUserInterface") as? Bool ?? false
        if on { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        body()
        if on { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }

    struct Target {
        let pid: pid_t
        let app: AXUIElement
        let win: AXUIElement
        let frame: CGRect?

        init(pid: pid_t, app: AXUIElement, win: AXUIElement, frame: CGRect? = nil) {
            self.pid = pid; self.app = app; self.win = win; self.frame = frame
        }
    }

    /// 맨 앞 앱의 포커스 창. testApp 을 주면 그 이름의 앱 창(테스트용).
    /// Subrole·Minimized·Position·Size를 단 1회 일괄 IPC로 읽어 단축키 반응 지연을 줄인다.
    static func focused(testApp: String? = nil) -> Target? {
        let ra = testApp != nil
            ? NSWorkspace.shared.runningApplications.first {
                ($0.localizedName == testApp || $0.executableURL?.lastPathComponent == testApp)
                    && !(attr(AXUIElementCreateApplication($0.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? []).isEmpty
              }
            : NSWorkspace.shared.frontmostApplication
        guard let pid = ra?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        setTimeout(app, lookupTimeout)

        // 일반 창인지 판별하면서 현재 위치·크기까지 한 번의 IPC로 함께 읽어 온다.
        let keys = [kAXSubroleAttribute, kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute]
        func inspect(_ e: AXUIElement) -> (ok: Bool, frame: CGRect?) {
            setTimeout(e, lookupTimeout)
            if let vals = copyMultiple(e, keys) {
                let sub = vals[0] as? String
                let min = vals[1] as? Bool ?? false
                guard sub == (kAXStandardWindowSubrole as String), !min else { return (false, nil) }
                if let p = decodePoint(vals[2]), let s = decodeSize(vals[3]) {
                    return (true, CGRect(origin: p, size: s))
                }
                return (true, nil)
            }
            let ok = (attr(e, kAXSubroleAttribute) as? String) == (kAXStandardWindowSubrole as String)
                && !(attr(e, kAXMinimizedAttribute) as? Bool ?? false)
            return (ok, ok ? frame(e) : nil)
        }

        if let f = attr(app, kAXFocusedWindowAttribute) {
            let e = f as! AXUIElement
            let res = inspect(e)
            if res.ok { return Target(pid: pid, app: app, win: e, frame: res.frame) }
        }
        if let m = attr(app, kAXMainWindowAttribute) {
            let e = m as! AXUIElement
            let res = inspect(e)
            if res.ok { return Target(pid: pid, app: app, win: e, frame: res.frame) }
        }
        for e in (attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            let res = inspect(e)
            if res.ok { return Target(pid: pid, app: app, win: e, frame: res.frame) }
        }
        return nil
    }

    /// pid 의 창 중 wid(우선) 또는 frame 이 같은 창. wid가 있으면 AX.frame 반복 조회 없이 즉시 찾는다.
    static func window(pid: pid_t, wid: CGWindowID? = nil, matching r: CGRect) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        setTimeout(app, lookupTimeout)
        let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if let wid, let hit = ws.first(where: { windowNumber($0) == wid }) {
            setTimeout(hit, liveTimeout)
            return hit
        }
        if let hit = ws.first(where: { frame($0).map { Geo.same($0, r, tol: 4) } ?? false }) {
            setTimeout(hit, liveTimeout)
            return hit
        }
        return nil
    }
}

/// 윈도우 서버에서 창 위치 읽기. 앱을 거치지 않아서, 시스템 애니메이션 중에 읽어도 그 앱의 그리기를 방해하지 않음.
/// (AX 로 읽으면 앱 메인 스레드가 답해야 해서, 크롬처럼 무거운 앱은 애니메이션 끝부분이 끊길 수 있음)
enum WS {
    static func windowID(pid: pid_t, frame: CGRect) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for d in list where (d[kCGWindowOwnerPID as String] as? pid_t) == pid && (d[kCGWindowLayer as String] as? Int) == 0 {
            if let bd = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd),
               Geo.same(r, frame, tol: 2), let n = d[kCGWindowNumber as String] as? Int { return CGWindowID(n) }
        }
        return nil
    }
    static func frame(_ id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let d = list.first, let bd = d[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bd)
    }
}
