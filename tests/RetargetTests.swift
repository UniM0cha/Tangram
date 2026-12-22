// swiftc src/Retarget.swift tests/RetargetTests.swift -o /tmp/retarget-tests && /tmp/retarget-tests
import Foundation
import CoreGraphics
import SwiftUI

@main
struct RetargetTests {
    static func main() {
        let spring = Spring(duration: 0.24, bounce: 0.0)
        var t = spring.settlingDuration
        while t > 0.01, abs(1 - spring.value(target: 1.0, initialVelocity: 0, time: t)) < 0.01 { t -= 0.001 }
        let end = max(0.02, t + 0.001)
        let residual = 1 - spring.value(target: 1.0, initialVelocity: 0, time: end)

        let bounds = CGRect(x: 0, y: 38, width: 1710, height: 1074)
        let initial = CGRect(x: 155, y: 75, width: 1400, height: 1000)
        let right = CGRect(x: 855, y: 38, width: 855, height: 1074)

        // 1. 초기 속도가 0이면 일반 스프링 보간과 수학적으로 동일해야 한다.
        do {
            let rs = RectSpring(from: initial, to: right, velocity: .zero, spring: spring, duration: 0.24, end: end, bounds: bounds)
            for step in 0...16 {
                let tm = min(end, Double(step) / 60.0)
                let f = rs.frame(at: tm)
                let p = tm >= end ? 1.0 : spring.value(target: 1.0, initialVelocity: 0, time: tm) + residual * (tm / end) * (tm / end)
                let k = CGFloat(p)
                let expected = CGRect(
                    x: initial.minX + (right.minX - initial.minX) * k,
                    y: initial.minY + (right.minY - initial.minY) * k,
                    width: initial.width + (right.width - initial.width) * k,
                    height: initial.height + (right.height - initial.height) * k
                )
                precondition(abs(f.minX - expected.minX) < 0.001)
                precondition(abs(f.minY - expected.minY) < 0.001)
                precondition(abs(f.width - expected.width) < 0.001)
                precondition(abs(f.height - expected.height) < 0.001)
            }
            precondition(rs.frame(at: end) == right)
        }

        // 2. 같은 방향 연속 이동: 기존 속도를 이어받아 역방향 제동 없이 단조 수렴해야 한다.
        do {
            let mid = CGRect(x: 480, y: 56, width: 1127, height: 1038)
            let zeroRS = RectSpring(from: mid, to: right, velocity: .zero, spring: spring, duration: 0.24, end: end, bounds: bounds)
            // 폭이 계속 줄어드는 중 (minX는 +, maxX는 - 또는 유지 -> width velocity -2500 pt/s)
            let vel = EdgeVelocity(minX: 2500, minY: -200, maxX: 0, maxY: 300)
            let contRS = RectSpring(from: mid, to: right, velocity: vel, spring: spring, duration: 0.24, end: end, bounds: bounds)
            // 초반 33ms 동안 초기 속도가 있는 쪽이 정지 출발보다 더 앞서 나가야 함(인위적 제동 없음)
            precondition(contRS.frame(at: 0.016).minX > zeroRS.frame(at: 0.016).minX)
            precondition(contRS.frame(at: 0.033).minX > zeroRS.frame(at: 0.033).minX)
            precondition(contRS.frame(at: 0.033).width < zeroRS.frame(at: 0.033).width)
            // 끝까지 bounds 안에서 목표에 정확히 도착
            var prevX = mid.minX
            for step in 1...16 {
                let tm = min(end, Double(step) / 60.0)
                let f = contRS.frame(at: tm)
                precondition(bounds.insetBy(dx: -0.01, dy: -0.01).contains(f))
                precondition(f.minX >= prevX - 0.5)
                prevX = f.minX
            }
            precondition(contRS.frame(at: end) == right)
        }

        // 3. 반대 방향 전환: 과도한 역방향 튕김 없이 부드럽게 방향을 틀고 화면 안에 남아야 한다.
        do {
            let mid = CGRect(x: 480, y: 56, width: 1127, height: 1038)
            let zeroRS = RectSpring(from: mid, to: right, velocity: .zero, spring: spring, duration: 0.24, end: end, bounds: bounds)
            let revVel = EdgeVelocity(minX: -4500, minY: 0, maxX: -4500, maxY: 0)
            let revRS = RectSpring(from: mid, to: right, velocity: revVel, spring: spring, duration: 0.24, end: end, bounds: bounds)
            // 초반에는 기존 왼쪽 관성 때문에 정지 출발보다 덜 오른쪽으로 가야 함 (꺾임 완화)
            precondition(revRS.frame(at: 0.016).minX < zeroRS.frame(at: 0.016).minX)
            // 역방향 오버슈트가 24pt를 넘지 않고 모든 프레임이 bounds 안에 있어야 함
            var minObservedX = mid.minX
            for step in 0...60 {
                let tm = end * Double(step) / 60.0
                let f = revRS.frame(at: tm)
                minObservedX = min(minObservedX, f.minX)
                precondition(bounds.insetBy(dx: -0.01, dy: -0.01).contains(f))
                precondition(f.width >= 1 && f.height >= 1)
            }
            precondition(mid.minX - minObservedX <= 24.5)
            precondition(revRS.frame(at: end) == right)
        }

        // 4. Retarget 샘플 기록 및 3프레임 가속도 외삽/경계 안전성 검증
        do {
            var r = Retarget()
            precondition(r.edgeVelocity() == .zero)
            r.record(CGRect(x: 100, y: 40, width: 1000, height: 800), at: 0.000)
            // 너무 짧은 간격(< 4ms)은 무시
            r.record(CGRect(x: 999, y: 40, width: 1000, height: 800), at: 0.002)
            precondition(r.edgeVelocity() == .zero)
            r.record(CGRect(x: 120, y: 40, width: 980, height: 800), at: 0.016)
            r.record(CGRect(x: 160, y: 40, width: 940, height: 800), at: 0.032)
            let v = r.edgeVelocity()
            // 가속 중(v1=1250, v2=2500)이므로 외삽 속도는 v2(2500)보다 크고 1.5*v2(3750) 이하여야 함
            precondition(v.minX > 2500 && v.minX <= 3750.1)
            precondition(abs(v.maxX) < 0.01) // maxX = 1100 일정
            // 오래된 간격(>= 80ms)은 속도 0 반환
            var stale = Retarget()
            stale.record(CGRect(x: 0, y: 0, width: 500, height: 500), at: 0.0)
            stale.record(CGRect(x: 100, y: 0, width: 500, height: 500), at: 0.1)
            precondition(stale.edgeVelocity() == .zero)
        }

        print("RetargetTests PASSED")
    }
}
