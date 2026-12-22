import Foundation
import CoreGraphics
import SwiftUI

/// 네 변(minX, minY, maxX, maxY)의 순간 속도 (pt/s).
struct EdgeVelocity: Equatable {
    var minX: Double = 0
    var minY: Double = 0
    var maxX: Double = 0
    var maxY: Double = 0

    static let zero = EdgeVelocity()
    var isZero: Bool { minX == 0 && minY == 0 && maxX == 0 && maxY == 0 }
}

/// 연속 입력 시 최근 세 프레임의 위치·속도·가속도를 기록해 새 스프링의 초기 속도로 넘긴다.
struct Retarget {
    private struct Sample { let rect: CGRect; let time: Double }
    private var samples: [Sample] = []

    var lastRect: CGRect? { samples.last?.rect }

    mutating func record(_ rect: CGRect, at time: Double) {
        guard time.isFinite else { return }
        if let last = samples.last, time - last.time < 0.004 { return }
        if samples.count == 3 { samples.removeFirst() }
        samples.append(Sample(rect: rect, time: time))
    }

    /// 최근 2~3프레임에서 네 변의 현재 속도를 추정한다.
    /// 3프레임이 있으면 가속도까지 반영해 마지막 샘플 시점의 순간 속도를 외삽한다.
    func edgeVelocity() -> EdgeVelocity {
        guard samples.count >= 2 else { return .zero }
        let b = samples[samples.count - 2]
        let c = samples[samples.count - 1]
        let dt = c.time - b.time
        guard dt > 0, dt < 0.08 else { return .zero }

        func component(_ value: (CGRect) -> CGFloat) -> Double {
            let v = Double(value(c.rect) - value(b.rect)) / dt
            guard samples.count == 3 else { return v }
            let a = samples[0]
            let prevDt = b.time - a.time
            guard prevDt > 0, prevDt < 0.08 else { return v }
            let prevV = Double(value(b.rect) - value(a.rect)) / prevDt
            let accel = (v - prevV) * 2 / (dt + prevDt)
            let extrapolated = v + 0.5 * accel * dt
            // 측정 노이즈로 외삽 속도가 과도하게 튀지 않도록 최근 구간 속도의 1.5배 안으로 제한한다.
            let cap = max(abs(v), abs(prevV)) * 1.5
            return max(-cap, min(cap, extrapolated))
        }

        return EdgeVelocity(
            minX: component(\.minX),
            minY: component(\.minY),
            maxX: component(\.maxX),
            maxY: component(\.maxY)
        )
    }
}

/// SwiftUI.Spring의 초기 속도(initialVelocity)를 사용해 네 변을 해석적으로 보간한다.
/// 초기 속도가 0이면 일반 스프링 보간과 수학적으로 동일하고, 연속 입력 시에는
/// 같은 방향은 감속 없이 관성을 유지하며 반대 방향은 꺾임 없이 부드럽게 방향을 튼다.
struct RectSpring {
    private struct Axis {
        let start: Double
        let target: Double
        let initialVelocity: Double
        let residual: Double

        init(start: Double, target: Double, velocity: Double, spring: Spring, duration: Double, end: Double) {
            self.start = start
            self.target = target
            let delta = target - start
            guard abs(delta) > 0.001, velocity != 0, velocity.isFinite else {
                self.initialVelocity = 0
                let base = spring.value(target: delta, initialVelocity: 0, time: end)
                self.residual = delta - base
                return
            }
            let omega = 2 * Double.pi / max(0.05, duration)
            let clamped: Double
            if velocity * delta < 0 {
                // 반대 방향 전환: 과도한 역방향 튕김을 최대 min(24pt, 이동 거리의 15%)로 제한한다.
                let maxOvershoot = min(24.0, abs(delta) * 0.15)
                let maxOppV = maxOvershoot * M_E * omega
                clamped = max(-maxOppV, min(maxOppV, velocity))
            } else {
                // 같은 방향 연속 이동: 목표를 과도하게 넘치지 않는 범위에서 기존 속도를 그대로 이어간다.
                let maxSameV = max(abs(delta) * omega * 1.2, 600.0)
                clamped = max(-maxSameV, min(maxSameV, velocity))
            }
            self.initialVelocity = clamped
            let base = spring.value(target: delta, initialVelocity: clamped, time: end)
            self.residual = delta - base
        }

        func value(spring: Spring, at time: Double, end: Double) -> Double {
            if time <= 0 { return start }
            if time >= end { return target }
            let x = time / end
            return start + spring.value(target: target - start, initialVelocity: initialVelocity, time: time) + residual * x * x
        }
    }

    let from: CGRect
    let to: CGRect
    let bounds: CGRect?
    let spring: Spring
    let end: Double
    private let clampToBounds: Bool
    private let minXAxis: Axis
    private let minYAxis: Axis
    private let maxXAxis: Axis
    private let maxYAxis: Axis

    init(from: CGRect, to: CGRect, velocity: EdgeVelocity, spring: Spring, duration: Double, end: Double, bounds: CGRect?) {
        self.from = from
        self.to = to
        self.bounds = bounds
        self.spring = spring
        self.end = end
        self.clampToBounds = bounds.map { $0.contains(from) && $0.contains(to) } ?? false
        self.minXAxis = Axis(start: Double(from.minX), target: Double(to.minX), velocity: velocity.minX, spring: spring, duration: duration, end: end)
        self.minYAxis = Axis(start: Double(from.minY), target: Double(to.minY), velocity: velocity.minY, spring: spring, duration: duration, end: end)
        self.maxXAxis = Axis(start: Double(from.maxX), target: Double(to.maxX), velocity: velocity.maxX, spring: spring, duration: duration, end: end)
        self.maxYAxis = Axis(start: Double(from.maxY), target: Double(to.maxY), velocity: velocity.maxY, spring: spring, duration: duration, end: end)
    }

    func frame(at time: Double) -> CGRect {
        if time >= end { return to }
        var x0 = CGFloat(minXAxis.value(spring: spring, at: time, end: end))
        var y0 = CGFloat(minYAxis.value(spring: spring, at: time, end: end))
        var x1 = CGFloat(maxXAxis.value(spring: spring, at: time, end: end))
        var y1 = CGFloat(maxYAxis.value(spring: spring, at: time, end: end))
        if clampToBounds, let b = bounds {
            x0 = max(b.minX, min(b.maxX - 1, x0))
            y0 = max(b.minY, min(b.maxY - 1, y0))
            x1 = max(x0 + 1, min(b.maxX, x1))
            y1 = max(y0 + 1, min(b.maxY, y1))
        } else {
            x1 = max(x0 + 1, x1)
            y1 = max(y0 + 1, y1)
        }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}
