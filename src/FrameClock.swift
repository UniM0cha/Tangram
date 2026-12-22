import Foundation

/// 화면 갱신 시각과 AX 전송 시각을 분리한다. 전송 지연이 스프링 속도에 섞이지 않게 하며,
/// 무거운 앱이 한 주기를 넘길 때는 정수 vsync 분주(stride)와 백프레셔 건너뛰기로 위상 정렬을 유지한다.
struct FrameClock {
    let lead: Double
    private let timing: WriteTiming?
    private let start: Double
    private let duration: Double
    private let coldStart: Bool
    private let phaseAlign: Bool
    private var anchor: Double?
    private var elapsed: Double = 0
    private var skipped = 0.0
    private var hasEmitted = false
    private var ticksSinceSend = 0
    private var prevHasEmitted = false
    private var prevTicksSinceSend = 0
    private var lastWasDelayedFirst = false

    init(start: Double, duration: Double, maximumFPS: Int, timing: WriteTiming? = nil, coldStart: Bool = true, phaseAlign: Bool = true) {
        self.timing = timing
        self.start = start
        self.duration = duration
        self.coldStart = coldStart
        self.phaseAlign = phaseAlign
        lead = min(duration / 25, 1 / Double(max(60, maximumFPS)))
    }

    /// 전송 직전(sendAt) 시점에 writer가 여전히 바빠 프레임을 건너뛴 경우 발행 상태를 되돌려
    /// 다음 여유 vsync 틱에서 즉시 재개할 수 있게 한다.
    mutating func revertEmit() {
        hasEmitted = prevHasEmitted
        ticksSinceSend = prevHasEmitted ? max(prevTicksSinceSend, 1) : 0
    }

    /// 직전 틱이 콜드 첫 프레임 지연 전송이었는지 여부.
    /// 바로 다음 1틱(2번째 프레임)에 한해 isBusy 검사를 실제 전송 시각(sendAt)으로 미뤄 불필요한 스킵을 막는다.
    var shouldDeferBusyCheck: Bool { lastWasDelayedFirst }

    /// 현재 vsync 틱에서 전송할 (스프링 경과 시간, AX 전송 시각)을 계산한다.
    /// 직전 쓰기가 아직 끝나지 않았거나(writerBusy) 정수 분주(stride) 대기 틱이면 nil을 반환해
    /// 비정렬 전송을 막고 다음 깔끔한 vsync 위상에서 최신 프레임을 보낸다.
    /// 단, 마지막 완료 프레임(elapsed >= duration)은 건너뛰지 않고 항상 발행한다.
    mutating func sample(timestamp: Double, target: Double, writerBusy: Bool = false) -> (time: Double, sendAt: Double)? {
        let period = target - timestamp
        guard period > 0, period.isFinite else {
            let wall = max(lead, timestamp - (anchor ?? start))
            elapsed = max(elapsed, wall)
            if writerBusy && elapsed < duration { return nil }
            prevHasEmitted = hasEmitted
            prevTicksSinceSend = ticksSinceSend
            lastWasDelayedFirst = false
            hasEmitted = true
            ticksSinceSend = 0
            return (elapsed, timestamp)
        }
        if anchor == nil {
            // 첫 vsync 콜백에서 기준 시각을 고정한다.
            // 초반 미정렬 전송으로 인한 위치·크기 엇갈림과 2번째 프레임 중복/정지를 막고,
            // 콜백이 일찍 와도 최소 lead만큼 진행해 반응 지연을 줄인다.
            let rawWall = max(0, timestamp - start)
            let initial = min(max(rawWall, lead), period + lead)
            anchor = timestamp - initial
            elapsed = initial
        } else {
            let wall = max(0, timestamp - anchor!)
            // 콜백이 밀려도 여러 프레임을 한꺼번에 건너뛰지 않는다.
            // 가변 주사율(ProMotion) 전환은 실시간 period로 흡수하고, 총 보정량은 제한한다.
            let extra = max(0, wall - skipped - elapsed - period * 1.25)
            let budget = min(duration / 8, period * 2)
            skipped += min(extra, max(0, budget - skipped))
            elapsed = max(elapsed, wall - skipped)
        }

        let pace = timing?.pace(period: period) ?? (stride: 1, offset: WriteTiming.defaultOffset(period: period))
        let isFinal = elapsed >= duration
        if hasEmitted {
            ticksSinceSend += 1
        }
        if !isFinal {
            if writerBusy { return nil }
            if hasEmitted && ticksSinceSend < pace.stride { return nil }
        }
        let sendOffset: Double
        let delayedFirst: Bool
        if !phaseAlign {
            // 단일 속성(크기 전용 등) 리사이즈: 위상 지연 없이 vsync 틱에 즉시 전송하되
            // vsync 앵커링·백프레셔 건너뛰기·무거운 앱 stride 분주는 그대로 유지한다.
            sendOffset = 0
            delayedFirst = false
        } else if coldStart && !hasEmitted && !isFinal && pace.stride == 1 && pace.offset >= WriteTiming.defaultOffset(period: period) * 0.85 {
            // 유휴 창의 첫 콜드 프레임은 첫 번째 AX 쓰기가 현재 vsync에, 두 번째가 다음 vsync로 쪼개지기 쉽다.
            // 첫 틱만 다음 vsync 직전(최대 0.90*period, 다음 틱 최소 1.8ms 전)으로 보내 두 쓰기를 같은 커밋에 묶는다.
            sendOffset = min(period * 0.90, max(pace.offset, period - 0.0018))
            delayedFirst = sendOffset > pace.offset + 0.0005
        } else {
            sendOffset = pace.offset
            delayedFirst = false
        }
        prevHasEmitted = hasEmitted
        prevTicksSinceSend = ticksSinceSend
        lastWasDelayedFirst = delayedFirst
        hasEmitted = true
        ticksSinceSend = 0
        return (elapsed, timestamp + sendOffset)
    }
}

/// 한 앱(또는 중간 바 드래그 그룹)의 AX 쓰기 소요 시간을 실시간 추적한다.
/// 한 vsync 안에 끝나면 전송 시점을 마감 전으로 앞당기고,
/// 물리적으로 한 주기를 넘는 무거운 앱은 정수 vsync 분주(stride: 2~4)로 고정해 비동기 튐을 막는다.
final class WriteTiming {
    private let lock = NSLock()
    private var estimate: Double?
    private var deviation: Double = 0

    /// 실측 전 기본 전송 지연. 60Hz(16.67ms)에서 ~5.56ms, 120Hz(8.33ms)에서 ~2.78ms.
    static func defaultOffset(period: Double) -> Double {
        guard period > 0, period.isFinite else { return 0 }
        return min(period / 3, 0.009)
    }

    func record(seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let sample = min(seconds, 0.06)
        if let prev = estimate {
            // 느려질 때는 빠르게 반응해 프레임 누락을 막고, 빨라질 때는 완만하게 복귀한다.
            let alpha = sample > prev ? 0.35 : 0.12
            estimate = prev + (sample - prev) * alpha
            let diff = abs(sample - prev)
            let devAlpha = diff > deviation ? 0.25 : 0.10
            deviation += (diff - deviation) * devAlpha
        } else {
            estimate = sample
            deviation = sample * 0.15
        }
    }

    /// (정수 vsync 분주 stride, 현재 vsync 기준 최적 전송 오프셋)을 반환한다.
    func pace(period: Double) -> (stride: Int, offset: Double) {
        guard period > 0, period.isFinite else { return (1, 0) }
        let normal = Self.defaultOffset(period: period)
        lock.lock()
        let est = estimate
        let dev = deviation
        lock.unlock()
        guard let est else { return (1, normal) }

        // 스캔아웃 전 18% 여유(60Hz ≈ 3ms, 120Hz ≈ 1.5ms)를 남긴다.
        let commitMargin = period * 0.18
        let needed = est + dev
        let stride: Int
        if needed + commitMargin <= period {
            stride = 1
        } else {
            stride = min(4, max(2, Int(ceil((needed + commitMargin) / period))))
        }
        let budget = Double(stride) * period - commitMargin
        let offset = max(0, min(normal, budget - needed))
        return (stride, offset)
    }

    func offset(period: Double) -> Double {
        pace(period: period).offset
    }

    func stride(period: Double) -> Int {
        pace(period: period).stride
    }

    var currentEstimate: Double? {
        lock.lock(); defer { lock.unlock() }
        return estimate
    }
}

/// 번들 ID(또는 PID 폴백) 기준 LRU 캐시. 앱을 재실행해도 학습된 쓰기 시간 추정치를 유지한다.
final class WriteTimingCache {
    private let lock = NSLock()
    private let capacity: Int
    private var entries: [String: WriteTiming] = [:]
    private var order: [String] = []

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    func timing(forKey key: String) -> WriteTiming {
        lock.lock(); defer { lock.unlock() }
        if let existing = entries[key] {
            if order.last != key {
                order.removeAll { $0 == key }
                order.append(key)
            }
            return existing
        }
        if order.count >= capacity, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        let created = WriteTiming()
        entries[key] = created
        order.append(key)
        return created
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }
}
