// 직접 옮길 때의 움직임 곡선. macOS 기본 타일링 애니메이션을 재 보니 감쇠 스프링이라,
// 곡선 계산은 시스템 스프링 API(SwiftUI.Spring)에 맡기고 화면 주사율(CADisplayLink)에 맞춰 한 프레임씩 그림.
// 값 바꾸기: Prefs.animMs(스프링 duration) · Prefs.bounce(탄성) — Spring(duration:bounce:) 그대로.
import AppKit
import QuartzCore
import SwiftUI

final class SpringMotion: NSObject {
    struct Spec {
        let animMs: Double
        let bounce: Double
        let duration: Double
        let spring: Spring
        let end: Double
        let residual: Double
    }

    private static var cachedSpec: Spec?

    /// 현재 설정(Prefs.animMs, Prefs.bounce)에 대한 스프링과 꼬리 자르기(end/residual)를 캐시해
    /// 단축키를 누를 때마다 수백~천 회 Spring.value 루프를 중복 계산하지 않게 한다.
    static func currentSpec() -> Spec {
        let ms = Prefs.animMs, b = Prefs.bounce
        if let c = cachedSpec, c.animMs == ms, c.bounce == b { return c }
        let dur = max(0.05, ms / 1000)
        let s = Spring(duration: dur, bounce: b)
        let (end, residual) = cut(s)
        let spec = Spec(animMs: ms, bounce: b, duration: dur, spring: s, end: end, residual: residual)
        cachedSpec = spec
        return spec
    }

    /// 기본 타일링과 가장 비슷한 값: duration 0.24, bounce 0 (측정 곡선과 오차 약 3%)
    static var current: Spring { currentSpec().spring }

    /// ProMotion(120Hz) 및 고주사율 디스플레이에서 애니메이션 시작 즉시 최대 주사율로 동작하도록 요청한다.
    static func frameRateRange(for screen: NSScreen) -> CAFrameRateRange {
        let native = Float(max(30, screen.maximumFramesPerSecond))
        return CAFrameRateRange(minimum: min(60, native), maximum: native, preferred: native)
    }

    private var link: CADisplayLink?
    private weak var linkScreen: NSScreen?
    private var start: CFTimeInterval = 0
    private(set) var spring = Spring()
    private(set) var elapsed = 0.0
    private(set) var end: Double = 0.25        // 이 시간에 정확히 1 에 도착
    private var residual: Double = 0           // end 시점에 스프링이 아직 못 간 남은 거리
    private var step: ((Double) -> Void)?
    private var finish: ((Bool) -> Void)?
    private var isBusy: (() -> Bool)?
    private var phaseAlignActive = false
    private var clock: FrameClock?
    private var timer: DispatchSourceTimer?
    private var pendingTick = false
    private var lastTickTimestamp: CFTimeInterval = 0
    private var lastTickTarget: CFTimeInterval = 0

    deinit {
        timer?.cancel()
        link?.invalidate()
    }

    /// step(진행률 0→1, bounce 가 있으면 1을 살짝 넘을 수 있음), 끝나면 done(자연 완료 여부)
    /// - alignWrites: 위치+크기 동시 변경 시 vsync 위상 지연 정렬까지 적용
    /// - paceWrites: 크기 단독 리사이즈·모니터 이동·끌기 복원 등에서 위상 지연(0ms) 없이 vsync 앵커링·백프레셔·stride 분주만 적용
    func run(screen: NSScreen? = nil, alignWrites: Bool = false, paceWrites: Bool = false, timing: WriteTiming? = nil,
             isBusy: (() -> Bool)? = nil,
             step: @escaping (Double) -> Void, done: @escaping (Bool) -> Void) {
        let display = screen ?? NSScreen.main ?? NSScreen.screens[0]
        let useClock = alignWrites || paceWrites
        // 앞 움직임이 같은 디스플레이에서 진행 중이면 CADisplayLink를 재사용해 방향 전환 시 프레임 공백을 없앤다.
        let reuseLink = link != nil && linkScreen === display
        let carryTick = reuseLink && pendingTick && lastTickTarget > CACurrentMediaTime()
        let carryTimestamp = lastTickTimestamp
        let carryTarget = lastTickTarget
        interruptPrevious(keepLink: reuseLink)

        let spec = SpringMotion.currentSpec()
        spring = spec.spring
        end = spec.end
        residual = spec.residual
        self.step = step
        self.finish = done
        self.isBusy = isBusy
        self.phaseAlignActive = alignWrites
        start = CACurrentMediaTime()
        clock = useClock ? FrameClock(start: start, duration: end, maximumFPS: display.maximumFramesPerSecond,
                                      timing: timing, coldStart: !reuseLink, phaseAlign: alignWrites) : nil
        elapsed = 0

        // FrameClock 페이싱이 꺼져 있을 때만 즉시 0 프레임을 그린다(Outline 등).
        // 켜져 있으면 첫 vsync 틱부터 정렬·앵커링해 초반 불규칙 프레임과 2번째 프레임 정지를 막는다.
        if !useClock {
            step(0)
        }
        if !reuseLink {
            let l = display.displayLink(target: self, selector: #selector(tick(_:)))
            l.preferredFrameRateRange = Self.frameRateRange(for: display)
            l.add(to: .main, forMode: .common)
            link = l
            linkScreen = display
        } else if alignWrites && carryTick {
            // 직전 vsync의 전송 시각(sendAt)이 아직 지나지 않았다면 그 슬롯을 새 움직임이 이어받아 프레임 누락을 없앤다.
            dispatchTick(timestamp: carryTimestamp, target: carryTarget)
        }
    }

    /// 기존 호환 시그니처 (자연 완료·중단 구분이 필요 없는 호출자용)
    func run(screen: NSScreen? = nil, alignWrites: Bool = false, paceWrites: Bool = false, timing: WriteTiming? = nil,
             isBusy: (() -> Bool)? = nil,
             step: @escaping (Double) -> Void, done: @escaping () -> Void) {
        run(screen: screen, alignWrites: alignWrites, paceWrites: paceWrites, timing: timing, isBusy: isBusy, step: step, done: { _ in done() })
    }

    @objc private func tick(_ l: CADisplayLink) {
        guard l === link else { return }
        lastTickTimestamp = l.timestamp
        lastTickTarget = l.targetTimestamp
        dispatchTick(timestamp: l.timestamp, target: l.targetTimestamp)
    }

    private func dispatchTick(timestamp: CFTimeInterval, target: CFTimeInterval) {
        cancelTimer()
        guard clock != nil else {
            let t = timestamp >= start ? timestamp - start : CACurrentMediaTime() - start
            advance(t)
            return
        }
        let deferBusy = clock?.shouldDeferBusyCheck ?? false
        // 단일 속성(paceWrites, alignWrites=false)은 pos/size 찢어짐이 없으므로 isBusy 스킵 대신
        // AXWriter/DragWriter 최신값 병합에 맡겨 120Hz에서 0.1ms 초과로 프레임 전체를 버리는 현상을 막는다.
        let checkBusy = phaseAlignActive && (isBusy != nil)
        let busyNow = (!checkBusy || deferBusy) ? false : (isBusy?() ?? false)
        guard let frame = clock?.sample(timestamp: timestamp, target: target, writerBusy: busyNow) else {
            // 직전 쓰기가 아직 진행 중이거나 정수 분주 대기 틱: 비정렬 발사 없이 다음 vsync 위상을 기다린다.
            return
        }
        let isFinal = frame.time >= end
        let delay = frame.sendAt - CACurrentMediaTime()
        // 마지막 프레임도 동일한 vsync 위상에 맞춰 전송해 끝부분 프레임 간격 튐을 막는다.
        // 일반 틱은 vsync 시작 시점에 백프레셔(isBusy)를 검사해 무거운 앱의 여유 구간을 보존하고,
        // 콜드 첫 프레임 직후 1틱에 한해 실제 전송 시각(sendAt)에 검사해 2번째 프레임이 불필요하게 건너뛰어지지 않게 한다.
        guard delay > 0.0002 else {
            if checkBusy && deferBusy && !isFinal && (isBusy?() ?? false) {
                clock?.revertEmit()
                return
            }
            advance(frame.time)
            return
        }
        schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.pendingTick = false
            if checkBusy && deferBusy && !isFinal && (self.isBusy?() ?? false) {
                self.clock?.revertEmit()
                return
            }
            self.advance(frame.time)
        }
        pendingTick = true
    }

    private func advance(_ t: Double) {
        pendingTick = false
        elapsed = min(t, end)
        if t >= end {
            step?(1)
            finishMotion(completed: true)
            return
        }
        step?(SpringMotion.progress(spring, t, end: end, residual: residual))
    }

    private func schedule(after delay: Double, _ action: @escaping () -> Void) {
        cancelTimer()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        t.setEventHandler { [weak self, weak t] in
            guard let self, let t, self.timer === t else { return }
            self.timer = nil
            t.cancel()
            action()
        }
        timer = t
        t.resume()
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        pendingTick = false
    }

    private func interruptPrevious(keepLink: Bool) {
        cancelTimer()
        if !keepLink {
            link?.invalidate()
            link = nil
            linkScreen = nil
        }
        let f = finish
        finish = nil
        step = nil
        isBusy = nil
        clock = nil
        f?(false)
    }

    private func finishMotion(completed: Bool) {
        cancelTimer()
        link?.invalidate()
        link = nil
        linkScreen = nil
        let f = finish
        finish = nil
        step = nil
        isBusy = nil
        clock = nil
        f?(completed)
    }

    func complete() {
        finishMotion(completed: false)
    }

    /// 스프링 꼬리 자르기.
    /// 스프링은 끝에서 점점 느려져서 0.98 → 1 의 마지막 2%(1237px 이동이면 약 25px)를 100ms 넘게 1~5px씩 기어감 → 멈추기 직전 걸리는 느낌.
    /// 남은 거리가 1% 안으로 들어와 다시 안 벗어나는 시간(end)을 찾고, 그때 남은 거리(residual)를 처음부터 조금씩 나눠 더해서
    /// 곡선 모양은 그대로, end 에 정확히 1 에 닿게 함. (duration 0.24 → 약 0.25초에 끝, 예전엔 0.32초)
    static let cutTolerance = 0.01
    static func cut(_ s: Spring) -> (end: Double, residual: Double) {
        var t = s.settlingDuration
        while t > 0.01, abs(1 - s.value(target: 1.0, initialVelocity: 0, time: t)) < cutTolerance { t -= 0.001 }
        let end = max(0.02, t + 0.001)
        return (end, 1 - s.value(target: 1.0, initialVelocity: 0, time: end))
    }
    static func progress(_ s: Spring, _ t: Double, end: Double, residual: Double) -> Double {
        if t >= end { return 1 }
        let x = t / end
        return s.value(target: 1.0, initialVelocity: 0, time: t) + residual * x * x   // 남은 거리를 뒤쪽에 몰아서(가속) 더함
    }

    /// 픽셀에 맞춘 중간 위치. 네 변을 각각 반올림함.
    /// (CGRect.integral 은 왼쪽은 내림·오른쪽은 올림이라, 소수점 위치에 따라 폭이 프레임마다 ±1 바뀌어 가장자리가 떨림)
    static func lerpPixel(_ a: CGRect, _ b: CGRect, _ p: Double) -> CGRect {
        pixelAlign(lerp(a, b, p))
    }

    static func pixelAlign(_ r: CGRect) -> CGRect {
        let x0 = r.minX.rounded(), y0 = r.minY.rounded(), x1 = r.maxX.rounded(), y1 = r.maxY.rounded()
        return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    static func lerp(_ a: CGRect, _ b: CGRect, _ p: Double) -> CGRect {
        let k = CGFloat(p)
        return CGRect(x: a.minX + (b.minX - a.minX) * k, y: a.minY + (b.minY - a.minY) * k,
                      width: a.width + (b.width - a.width) * k, height: a.height + (b.height - a.height) * k)
    }
}
