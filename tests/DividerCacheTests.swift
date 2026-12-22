// swiftc src/AX.swift src/FrameClock.swift src/FrameOrder.swift src/Motion.swift src/Prefs.swift src/Retarget.swift src/Tiler.swift src/Tracer.swift src/Divider.swift tests/DividerCacheTests.swift -o /tmp/divider-cache-tests && /tmp/divider-cache-tests
import Foundation
import CoreGraphics

@main
struct DividerCacheTests {
    static func main() {
        let cache = Divider.SafeShrinkCache()
        let wid: CGWindowID = 4242

        // 1. 초기 상태: 안전 기록 없음
        precondition(!cache.isSafe(wid: wid, vertical: true, length: 800, now: 100))
        precondition(!cache.isSafe(wid: 0, vertical: true, length: 800, now: 100))

        // 2. 600pt까지 정상 축소 기록 -> >= 600pt는 안전, < 600pt는 재검사 필요
        cache.recordSuccess(wid: wid, vertical: true, length: 600, now: 100)
        precondition(cache.isSafe(wid: wid, vertical: true, length: 800, now: 105))
        precondition(cache.isSafe(wid: wid, vertical: true, length: 600, now: 105))
        precondition(!cache.isSafe(wid: wid, vertical: true, length: 599, now: 105))
        // 가로축(vertical=false)은 별도 관리
        precondition(!cache.isSafe(wid: wid, vertical: false, length: 800, now: 105))

        // 3. 더 작은 450pt까지 통과 -> 안전 하한이 450pt로 갱신
        cache.recordSuccess(wid: wid, vertical: true, length: 450, now: 110)
        precondition(cache.isSafe(wid: wid, vertical: true, length: 450, now: 112))
        precondition(!cache.isSafe(wid: wid, vertical: true, length: 449, now: 112))

        // 4. 최소 크기 걸림(actual = 520pt) 발생 시 안전 하한이 522pt 이상으로 즉시 상향
        cache.recordStuck(wid: wid, vertical: true, actual: 520, now: 115)
        precondition(!cache.isSafe(wid: wid, vertical: true, length: 520, now: 116))
        precondition(cache.isSafe(wid: wid, vertical: true, length: 522, now: 116))

        // 5. TTL(30초) 만료 후에는 다시 재검사하도록 false 반환
        precondition(!cache.isSafe(wid: wid, vertical: true, length: 800, now: 150))

        // 6. PaneTiming: 비대칭(무거운 창 + 가벼운 창)에서만 빠른 창을 2차 파동으로 넘기고, 대칭은 순수 병렬 유지
        let pt = Divider.PaneTiming()
        let heavyWID: CGWindowID = 1001, lightWID: CGWindowID = 1002
        precondition(pt.estimate(wid: heavyWID, now: 10) == nil)
        pt.record(wid: heavyWID, seconds: 0.015, now: 10)
        pt.record(wid: lightWID, seconds: 0.001, now: 10)
        let hEst = pt.estimate(wid: heavyWID, now: 11)!
        let lEst = pt.estimate(wid: lightWID, now: 11)!
        precondition(Divider.PaneTiming.shouldDeferFastPane(estimate: lEst, maxEstimate: hEst))
        precondition(!Divider.PaneTiming.shouldDeferFastPane(estimate: hEst, maxEstimate: hEst))
        // 가벼운 창끼리(1.5ms vs 5ms)는 지연하지 않음 (순수 병렬)
        precondition(!Divider.PaneTiming.shouldDeferFastPane(estimate: 0.0015, maxEstimate: 0.005))
        // 무거운 창끼리(11ms vs 15ms)도 지연하지 않음 (순수 병렬)
        precondition(!Divider.PaneTiming.shouldDeferFastPane(estimate: 0.011, maxEstimate: 0.015))
        // 알 수 없는 창(nil)은 1차 파동에서 바로 실행
        precondition(!Divider.PaneTiming.shouldDeferFastPane(estimate: nil, maxEstimate: 0.015))
        // TTL 만료 후 nil 반환
        precondition(pt.estimate(wid: heavyWID, now: 50) == nil)

        print("DividerCacheTests PASSED")
    }
}
