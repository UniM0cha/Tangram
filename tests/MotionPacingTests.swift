// swiftc src/FrameClock.swift src/Motion.swift tests/MotionPacingTests.swift -o /tmp/motion-tests && /tmp/motion-tests
import AppKit
import QuartzCore

enum Prefs {
    static let animMs: Double = 240
    static let bounce: Double = 0
}

@main
struct MotionPacingTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let screen = NSScreen.main ?? NSScreen.screens[0]
        let period = 1.0 / Double(max(60, screen.maximumFramesPerSecond))
        let motion = SpringMotion()
        let timing = WriteTiming()
        timing.record(seconds: 0.003)

        // 1. alignWrites = true: run() 직후 미정렬 프레임이 발생하지 않고, 첫 vsync부터 정렬 실행 + 자연 완료(true) 확인
        var steps1: [(t: Double, p: Double, elapsed: Double)] = []
        var completed1: Bool?
        var ranSync = false
        let t0 = CACurrentMediaTime()
        motion.run(screen: screen, alignWrites: true, timing: timing, step: { p in
            if CACurrentMediaTime() - t0 < 0.0005 && steps1.isEmpty { ranSync = true }
            steps1.append((CACurrentMediaTime() - t0, p, motion.elapsed))
        }, done: { completed in
            completed1 = completed
        })
        precondition(!ranSync, "alignWrites=true must not fire an unaligned frame synchronously inside run()")
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        precondition(completed1 == true, "First motion should complete naturally")
        precondition(steps1.count >= 12, "Expected >= 12 paced frames, got \(steps1.count)")
        precondition(steps1.last?.p == 1.0, "Final progress must be 1.0")

        var gaps: [Double] = []
        for i in 1..<steps1.count {
            gaps.append((steps1[i].t - steps1[i - 1].t) * 1000)
            precondition(steps1[i].elapsed >= steps1[i - 1].elapsed)
        }
        gaps.sort()
        let p50 = gaps[gaps.count / 2]
        let p95 = gaps[Int(Double(gaps.count - 1) * 0.95)]
        let maxGap = gaps.last ?? 0
        print(String(format: "Single run: frames=%d p50=%.2fms p95=%.2fms max=%.2fms (period=%.2fms)",
                     steps1.count, p50, p95, maxGap, period * 1000))
        precondition(p95 < period * 1000 * 1.35, "Strict timer p95 gap too wide: \(p95)ms")

        // 2. 같은 화면에서 도중 retarget (여러 위상에서 반복): 프레임 누락 없이 1주기 간격 유지 확인
        for delayMs in [72.0, 75.0, 79.0, 83.0] {
            var firstDone: Bool?
            var secondDone: Bool?
            var lastFirstT: Double = 0
            var firstSecondT: Double = 0
            let t1 = CACurrentMediaTime()
            motion.run(screen: screen, alignWrites: true, timing: timing, step: { _ in
                lastFirstT = CACurrentMediaTime()
            }, done: { completed in
                firstDone = completed
            })
            RunLoop.main.run(until: Date().addingTimeInterval(delayMs / 1000.0))
            let retargetAt = CACurrentMediaTime()
            motion.run(screen: screen, alignWrites: true, timing: timing, step: { _ in
                if firstSecondT == 0 { firstSecondT = CACurrentMediaTime() }
            }, done: { completed in
                secondDone = completed
            })
            precondition(firstDone == false, "Interrupted motion must report completed=false")
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(secondDone == true, "Retargeted motion must report completed=true")
            let retargetLatencyMs = (firstSecondT - retargetAt) * 1000
            let seamGapMs = (firstSecondT - lastFirstT) * 1000
            print(String(format: "Retarget@%.0fms: latency=%.2fms seamGap=%.2fms (total=%.1fms)",
                         delayMs, retargetLatencyMs, seamGapMs, (CACurrentMediaTime() - t1) * 1000))
            precondition(seamGapMs < period * 1000 * 1.35, "Retarget dropped a frame: seamGap=\(seamGapMs)ms")
            precondition(retargetLatencyMs < period * 1000 * 1.35, "Retarget first frame too slow: \(retargetLatencyMs)ms")
        }

        // 3. 무거운 앱(stride=2) 정수 분주 실시간 검증: 중간 프레임 간격이 2*period(60Hz 기준 33.3ms)로 일정하게 유지되어야 함
        do {
            let heavy = WriteTiming()
            for _ in 0..<8 { heavy.record(seconds: period * 1.2) }
            precondition(heavy.stride(period: period) == 2)
            var times: [Double] = []
            var done = false
            motion.run(screen: screen, alignWrites: true, timing: heavy, step: { _ in
                times.append(CACurrentMediaTime())
            }, done: { completed in
                done = completed
            })
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let expectedStride2 = max(6, Int((0.25 / (period * 2)).rounded()))
            precondition(done && times.count >= expectedStride2 - 2 && times.count <= expectedStride2 + 4,
                         "Unexpected stride=2 frame count: \(times.count) (expected ~\(expectedStride2))")
            // 마지막 프레임 제외 중간 간격들이 모두 2*period ± 3ms 이내여야 함
            let midGaps = (1..<(times.count - 1)).map { (times[$0] - times[$0 - 1]) * 1000 }
            let targetMs = period * 2 * 1000
            print(String(format: "Stride=2 run: frames=%d midGaps=%@", times.count, midGaps.map { String(format: "%.1f", $0) }.joined(separator: ",")))
            for g in midGaps {
                precondition(abs(g - targetMs) < 3.5, "Stride=2 gap drifted: \(g)ms vs \(targetMs)ms")
            }
        }

        // 4. 백프레셔(isBusy) 건너뛰기 검증: 1프레임 바쁠 때 비정렬 발사 대신 다음 vsync(2*period)에 정렬 재개
        do {
            var busyTicksLeft = 0
            var count = 0
            var times: [Double] = []
            var done = false
            motion.run(screen: screen, alignWrites: true, timing: timing, isBusy: {
                if busyTicksLeft > 0 { busyTicksLeft -= 1; return true }
                return false
            }, step: { _ in
                count += 1
                times.append(CACurrentMediaTime())
                if count == 3 { busyTicksLeft = 1 }
            }, done: { completed in
                done = completed
            })
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(done && times.count >= 10)
            let gapAfterBusy = (times[3] - times[2]) * 1000
            print(String(format: "Backpressure skip: gapAfterBusy=%.2fms (expected ~%.2fms)", gapAfterBusy, period * 2 * 1000))
            precondition(abs(gapAfterBusy - period * 2 * 1000) < 3.5)
        }

        // 5. 다중 창 동시 애니메이션(2개 SpringMotion 동시 실행) 간섭 없음 검증
        do {
            let mA = SpringMotion(), mB = SpringMotion()
            var doneA = false, doneB = false
            var countA = 0, countB = 0
            mA.run(screen: screen, alignWrites: true, timing: timing, step: { _ in countA += 1 }, done: { doneA = $0 })
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            mB.run(screen: screen, alignWrites: true, timing: timing, step: { _ in countB += 1 }, done: { doneB = $0 })
            RunLoop.main.run(until: Date().addingTimeInterval(0.38))
            precondition(doneA && doneB && countA >= 12 && countB >= 12,
                         "Dual concurrent motions failed: A(\(doneA),\(countA)) B(\(doneB),\(countB))")
            print("Dual concurrent motions: A=\(countA) frames, B=\(countB) frames")
        }

        // 6. paceWrites=true (phaseAlign=false): 위상 지연 없이 vsync 틱에 즉시 발사 + 무거운 앱 stride=2 유지 확인
        do {
            let heavy = WriteTiming()
            for _ in 0..<8 { heavy.record(seconds: period * 1.2) }
            var times: [Double] = []
            var done = false
            motion.run(screen: screen, alignWrites: false, paceWrites: true, timing: heavy, step: { _ in
                times.append(CACurrentMediaTime())
            }, done: { completed in
                done = completed
            })
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let midGaps = (1..<(times.count - 1)).map { (times[$0] - times[$0 - 1]) * 1000 }
            let targetMs = period * 2 * 1000
            precondition(done && !midGaps.isEmpty)
            for g in midGaps {
                precondition(abs(g - targetMs) < 3.5, "paceWrites stride=2 gap drifted: \(g)ms vs \(targetMs)ms")
            }
            print(String(format: "PaceWrites stride=2: frames=%d p50=%.2fms (target=%.2fms)",
                         times.count, midGaps.sorted()[midGaps.count / 2], targetMs))
        }

        print("MotionPacingTests PASSED")
    }
}
