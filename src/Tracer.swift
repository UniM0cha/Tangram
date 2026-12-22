// 움직임 기록 (문제 확인용, 메뉴에서 켬): 동작마다 0.9초 동안 창 위치를 화면 프레임마다 윈도우 서버에서 읽어
// ~/Library/Logs/Tangram-trace.log 에 남김. 앱을 거치지 않아서 기록이 움직임에 영향을 주지 않음.
import AppKit
import QuartzCore

final class Tracer {
    static let shared = Tracer()
    private static var _enabled: Bool = Prefs.store.bool(forKey: "trace")
    static var enabled: Bool {
        get { _enabled }
        set { _enabled = newValue; Prefs.store.set(newValue, forKey: "trace") }
    }
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Tangram-trace.log")
    private var timer: Timer?

    func record(wid: CGWindowID?, label: String, to: CGRect) {
        guard Tracer.enabled, let wid else { return }
        timer?.invalidate()
        let t0 = CACurrentMediaTime()
        var lines = ["# \(Date()) \(label) target \(Int(to.minX)),\(Int(to.minY)) \(Int(to.width))x\(Int(to.height))"]
        var last: CGRect?
        let tm = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] tm in
            let t = CACurrentMediaTime() - t0
            if let f = WS.frame(wid), f != last {
                lines.append(String(format: "%6.1f %5d %5d %5d %5d", t * 1000, Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)))
                last = f
            }
            if t > 0.9 {
                tm.invalidate(); self?.timer = nil
                Tracer.append(lines.joined(separator: "\n") + "\n")
            }
        }
        RunLoop.main.add(tm, forMode: .common)
        timer = tm
    }

    /// 프레임별 기록 묶음: 메모리에 모았다가 끝날 때 한 번에 씀 (쓰는 동안 움직임 방해 안 하게)
    final class Session {
        private var lines: [String]
        private let t0 = CACurrentMediaTime()
        private var lastT: CFTimeInterval
        private(set) var maxGap = 0.0, maxAX = 0.0, frames = 0
        init(_ head: String) { lines = ["# \(Date()) \(head)"]; lastT = t0 }
        /// 프레임 하나: 앞 프레임과의 간격(gap), AX 쓰기에 걸린 시간(ax)
        func frame(_ what: String, ax: Double) {
            let t = CACurrentMediaTime(), gap = (t - lastT) * 1000
            lastT = t; frames += 1
            maxGap = max(maxGap, gap); maxAX = max(maxAX, ax)
            let flag = gap > 20 || ax > 8 ? "  ← 느림" : ""
            lines.append(String(format: "%7.1f 간격 %5.1f AX %5.1fms  ", (t - t0) * 1000, gap, ax) + what + flag)
        }
        func note(_ s: String) { lines.append(String(format: "%7.1f ", (CACurrentMediaTime() - t0) * 1000) + s) }
        func end(_ s: String = "") {
            lines.append(String(format: "= 프레임 %d, 최대 간격 %.1fms, 최대 AX %.1fms ", frames, maxGap, maxAX) + s)
            let text = lines.joined(separator: "\n") + "\n"
            DispatchQueue.global(qos: .utility).async { Tracer.append(text) }
        }
    }
    static func session(_ head: String) -> Session? { enabled ? Session(head) : nil }
    static func ms(_ f: () -> Void) -> Double { let a = CACurrentMediaTime(); f(); return (CACurrentMediaTime() - a) * 1000 }

    private static let fileLock = NSLock()
    static func append(_ s: String) {
        fileLock.lock(); defer { fileLock.unlock() }
        let d = Data(s.utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: url) }
    }
}
