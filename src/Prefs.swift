// 설정 저장 (com.choeyuesub.tangram)
import AppKit
import Carbon.HIToolbox

enum Action: String, CaseIterable {
    case left, right, up, down, fill, restore, center, prevDisplay, nextDisplay

    var label: String {
        switch self {
        case .left: return "왼쪽 (반쪽 → 1/4)"
        case .right: return "오른쪽 (반쪽 → 1/4)"
        case .up: return "위 (반쪽 → 1/4)"
        case .down: return "아래 (반쪽 → 1/4)"
        case .fill: return "화면 채우기"
        case .restore: return "원래 크기로 되돌리기"
        case .center: return "가운데로"
        case .prevDisplay: return "왼쪽 모니터로"
        case .nextDisplay: return "오른쪽 모니터로"
        }
    }
}

struct Shortcut: Equatable {
    var key: Int      // 가상 키 코드 (kVK_*)
    var mods: Int     // Carbon 수식키 (cmdKey | controlKey ...)

    static let cc = cmdKey | controlKey
    static let defaults: [Action: Shortcut] = [
        .left: .init(key: kVK_LeftArrow, mods: cc), .right: .init(key: kVK_RightArrow, mods: cc),
        .up: .init(key: kVK_UpArrow, mods: cc), .down: .init(key: kVK_DownArrow, mods: cc),
        .fill: .init(key: kVK_UpArrow, mods: optionKey), .restore: .init(key: kVK_DownArrow, mods: optionKey),
        .prevDisplay: .init(key: kVK_LeftArrow, mods: controlKey | shiftKey),
        .nextDisplay: .init(key: kVK_RightArrow, mods: controlKey | shiftKey),
    ]

    var display: String {
        var s = ""
        if mods & controlKey != 0 { s += "⌃" }
        if mods & optionKey != 0 { s += "⌥" }
        if mods & shiftKey != 0 { s += "⇧" }
        if mods & cmdKey != 0 { s += "⌘" }
        return s + Shortcut.keyName(key)
    }

    static func fromCocoa(_ f: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if f.contains(.command) { m |= cmdKey }
        if f.contains(.control) { m |= controlKey }
        if f.contains(.option) { m |= optionKey }
        if f.contains(.shift) { m |= shiftKey }
        return m
    }

    static let special: [Int: String] = [
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "⎋", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
        kVK_ANSI_KeypadEnter: "⌤",
    ]
    static func isFunctionKey(_ k: Int) -> Bool { (special[k] ?? "").hasPrefix("F") }

    /// 키 이름: 특수키 표, 아니면 현재 키보드 배열(영문 기준)로 글자를 구함
    static func keyName(_ k: Int) -> String {
        if let s = special[k] { return s }
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "#\(k)" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0; var len = 0; var chars = [UniChar](repeating: 0, count: 4)
        let st = data.withUnsafeBytes { raw -> OSStatus in
            let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            return UCKeyTranslate(layout, UInt16(k), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        }
        guard st == noErr, len > 0 else { return "#\(k)" }
        return String(utf16CodeUnits: chars, count: len).uppercased()
    }
}

enum Prefs {
    // 앱 안에서는 standard 가 같은 영역 (자기 번들 id 로 suiteName 을 주면 nil 이 나옴)
    static let store: UserDefaults = Bundle.main.bundleIdentifier == "com.choeyuesub.tangram"
        ? .standard : UserDefaults(suiteName: "com.choeyuesub.tangram")!

    /// 직접 옮길 때 스프링 duration(ms). 기본 240 = macOS 기본 타일링과 가장 비슷
    static let defaultMs: Double = 240
    // 120Hz 마우스 이벤트·단축키 핫패스에서 매번 UserDefaults를 두드리지 않도록 인메모리 캐시를 둔다.
    private static var _animMs: Double = {
        // 0.2.0 부터 스프링 곡선으로 바뀌어서, 예전 값(이징 곡선 기준)은 한 번 기본값으로 맞춤
        if store.integer(forKey: "curve") < 2 { store.set(defaultMs, forKey: "animMs"); store.set(2, forKey: "curve") }
        return store.object(forKey: "animMs") as? Double ?? defaultMs
    }()
    private static var _bounce: Double = store.object(forKey: "bounce") as? Double ?? 0
    private static var _liveMove: Bool = store.object(forKey: "liveMove") as? Bool ?? true
    private static var _restoreOnDrag: Bool = store.object(forKey: "restoreOnDrag") as? Bool ?? true
    private static var _divider: Bool = store.object(forKey: "divider") as? Bool ?? true

    static var animMs: Double {
        get { _animMs }
        set { _animMs = newValue; store.set(newValue, forKey: "animMs") }
    }
    /// 스프링 탄성 (-0.3 ~ 0.3). 0 = 튕김 없음(기본 타일링과 같음), + 는 살짝 튕김, - 는 더 무르게 멈춤
    static var bounce: Double {
        get { _bounce }
        set { _bounce = newValue; store.set(newValue, forKey: "bounce") }
    }
    /// 직접 옮길 때: true(기본) = 창 자체를 실시간으로 미끄러뜨림, false = 파란 테두리만 미끄러진 뒤 한 번에 옮김
    static var liveMove: Bool {
        get { _liveMove }
        set { _liveMove = newValue; store.set(newValue, forKey: "liveMove") }
    }
    /// Tangram 으로 배치한 창을 끌어서 옮기면 배치 전 크기로 돌아감
    static var restoreOnDrag: Bool {
        get { _restoreOnDrag }
        set { _restoreOnDrag = newValue; store.set(newValue, forKey: "restoreOnDrag") }
    }
    static var divider: Bool {
        get { _divider }
        set { _divider = newValue; store.set(newValue, forKey: "divider") }
    }

    /// 없으면 기본값, 지운 단축키는 key = -1 로 저장
    static func shortcut(_ a: Action) -> Shortcut? {
        if let d = store.dictionary(forKey: "key." + a.rawValue), let k = d["key"] as? Int, let m = d["mods"] as? Int {
            return k < 0 ? nil : Shortcut(key: k, mods: m)
        }
        return Shortcut.defaults[a]
    }
    static func setShortcut(_ a: Action, _ s: Shortcut?) {
        store.set(["key": s?.key ?? -1, "mods": s?.mods ?? 0], forKey: "key." + a.rawValue)
    }
    static func resetShortcuts() { Action.allCases.forEach { store.removeObject(forKey: "key." + $0.rawValue) } }
}

/// Carbon 전역 단축키. 앱이 같은 키를 쓰고 있어도 이쪽이 먼저 받음
enum HotKeys {
    private static var refs: [EventHotKeyRef] = []
    private static var handlers: [UInt32: () -> Void] = [:]
    private(set) static var failed: [Action] = []
    private static var installed = false

    static func install() {
        guard !installed else { return }; installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            HotKeys.handlers[hk.id]?()
            return noErr
        }, 1, &spec, nil, nil)
    }

    static func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll(); handlers.removeAll(); failed.removeAll()
    }

    /// 설정 창에서 단축키를 녹화하는 동안 true: 모두 해제해 두고, 다른 곳에서 다시 등록하려 해도 무시
    static var suspended = false {
        didSet { if suspended { unregisterAll() } }
    }

    static func registerAll(_ run: @escaping (Action) -> Void) {
        install(); unregisterAll()
        guard !suspended else { return }
        for (i, a) in Action.allCases.enumerated() {
            guard let s = Prefs.shortcut(a) else { continue }
            var ref: EventHotKeyRef?
            let id = UInt32(i + 1)
            let st = RegisterEventHotKey(UInt32(s.key), UInt32(s.mods), EventHotKeyID(signature: OSType(0x54414E47), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let r = ref { refs.append(r); handlers[id] = { dlog("hotkey \(a)"); run(a) } } else { failed.append(a) }
            dlog("register \(a) \(s.display) -> \(st)")
        }
    }
}
