// swiftc src/FrameClock.swift tests/FrameClockTests.swift -o /tmp/clock-tests && /tmp/clock-tests
import Foundation

@main
struct FrameClockTests {
    static func main() {
        // 1. 고정 주사율 (30/60/90/120/144Hz): 첫 틱 앵커링 및 중복 없는 단조 증가 확인
        for fps in [30, 60, 90, 120, 144] {
            var clock = FrameClock(start: 10, duration: 0.25, maximumFPS: fps)
            let period = 1 / Double(fps)
            let first = clock.sample(timestamp: 10, target: 10 + period)!
            precondition(first.time == clock.lead && clock.lead <= period)
            precondition(first.sendAt >= 10 && first.sendAt < 10 + period)

            var prevTime = first.time
            for n in 1...40 {
                let t = 10 + Double(n) * period
                let frame = clock.sample(timestamp: t, target: t + period)!
                let expected = clock.lead + Double(n) * period
                precondition(abs(frame.time - expected) < 0.000001)
                precondition(frame.time > prevTime)
                precondition(frame.sendAt >= t && frame.sendAt < t + period)
                prevTime = frame.time
            }
        }

        // 2. 첫 틱이 일찍(3ms) 오더라도 2번째 틱에서 중복(정지)이 생기지 않아야 한다.
        do {
            let period = 1.0 / 60.0
            var clock = FrameClock(start: 100.0, duration: 0.24, maximumFPS: 60)
            let f1 = clock.sample(timestamp: 100.003, target: 100.003 + period)!
            let f2 = clock.sample(timestamp: 100.003 + period, target: 100.003 + 2 * period)!
            precondition(abs(f1.time - clock.lead) < 0.000001)
            precondition(abs((f2.time - f1.time) - period) < 0.000001)
        }

        // 3. 첫 틱 지연·시간 역전·장기 스톨 안전성 확인
        do {
            var clock = FrameClock(start: 0, duration: 0.24, maximumFPS: 60)
            let late = clock.sample(timestamp: 0.05, target: 0.067)!
            precondition(late.time < 0.035 && late.time >= clock.lead)
            let early = clock.sample(timestamp: 0.01, target: 0.01)!
            precondition(early.time >= late.time)
            let stalled = clock.sample(timestamp: 0.32, target: 0.336)!
            precondition(stalled.time >= 0.24)
        }

        // 4. ProMotion 가변 주사율(120Hz -> 60Hz -> 80Hz -> 48Hz -> 120Hz) 전환 대응 검증
        do {
            let timing = WriteTiming()
            timing.record(seconds: 0.004)
            var clock = FrameClock(start: 50.0, duration: 0.25, maximumFPS: 120, timing: timing)
            let fpsSequence = [120.0, 120.0, 60.0, 80.0, 48.0, 120.0, 120.0, 60.0]
            var ts = 50.002
            var prev = 0.0
            for fps in fpsSequence {
                let p = 1.0 / fps
                let frame = clock.sample(timestamp: ts, target: ts + p)!
                precondition(frame.time > prev)
                precondition(frame.sendAt >= ts && frame.sendAt < ts + p)
                prev = frame.time
                ts += p
            }
        }

        // 5. WriteTiming: 빠른 앱·느린 앱·정수 vsync 분주(stride) 검증
        do {
            let fast = WriteTiming()
            for _ in 0..<8 { fast.record(seconds: 0.002) }
            precondition(fast.pace(period: 1.0 / 60.0).stride == 1)
            precondition(abs(fast.offset(period: 1.0 / 60.0) - (1.0 / 180.0)) < 0.0001)
            precondition(fast.pace(period: 1.0 / 120.0).stride == 1)
            precondition(abs(fast.offset(period: 1.0 / 120.0) - (1.0 / 360.0)) < 0.0001)

            // 120Hz(8.33ms)에서 11ms 걸리는 무거운 앱 -> stride 2(60fps = 16.67ms)로 깔끔하게 분주
            let heavy120 = WriteTiming()
            for _ in 0..<8 { heavy120.record(seconds: 0.011) }
            let p120 = heavy120.pace(period: 1.0 / 120.0)
            precondition(p120.stride == 2, "Expected stride 2 on 120Hz for 11ms app, got \(p120.stride)")
            precondition(p120.offset >= 0 && p120.offset + 0.011 <= 2.0 / 120.0)
            // 같은 11ms 앱이라도 60Hz(16.67ms)에서는 한 프레임 안에 들어오므로 stride 1 + 앞당긴 offset
            let p60 = heavy120.pace(period: 1.0 / 60.0)
            precondition(p60.stride == 1)
            precondition(p60.offset >= 0 && p60.offset < 0.003)

            // 60Hz(16.67ms)에서 20ms 걸리는 초중량 앱 -> stride 2(30fps = 33.33ms)
            let ultraHeavy = WriteTiming()
            for _ in 0..<8 { ultraHeavy.record(seconds: 0.020) }
            let uh60 = ultraHeavy.pace(period: 1.0 / 60.0)
            precondition(uh60.stride == 2)
            precondition(uh60.offset >= 0 && uh60.offset + 0.020 <= 2.0 / 60.0)

            // FrameClock이 stride=2에서 정확히 짝수 틱(0,2,4,...)만 발행하고 홀수 완료 프레임(11)은 건너뛰지 않는지 검증
            let period120 = 1.0 / 120.0
            var strideClock = FrameClock(start: 0, duration: 0.095, maximumFPS: 120, timing: heavy120)
            var emittedTicks: [Int] = []
            for n in 0..<12 {
                let ts = Double(n) * period120
                if strideClock.sample(timestamp: ts, target: ts + period120) != nil {
                    emittedTicks.append(n)
                }
            }
            precondition(emittedTicks == [0, 2, 4, 6, 8, 10, 11], "Unexpected stride ticks: \(emittedTicks)")

            // 백프레셔(writerBusy=true): 중간 프레임은 비정렬 발사를 막기 위해 건너뛰고, 완료 프레임은 항상 발행
            var bpClock = FrameClock(start: 0, duration: 0.10, maximumFPS: 60)
            let p60v = 1.0 / 60.0
            precondition(bpClock.sample(timestamp: 0, target: p60v, writerBusy: false) != nil)
            precondition(bpClock.sample(timestamp: p60v, target: 2 * p60v, writerBusy: true) == nil)
            precondition(bpClock.sample(timestamp: 2 * p60v, target: 3 * p60v, writerBusy: false) != nil)
            // 완료 시점(t >= 0.10)에는 writerBusy == true 여도 최종 목표 프레임을 반드시 발행해야 함
            precondition(bpClock.sample(timestamp: 0.12, target: 0.12 + p60v, writerBusy: true) != nil)

            // 스파이크 반응 및 비정상 입력 무시
            let spiky = WriteTiming()
            for _ in 0..<5 { spiky.record(seconds: 0.003) }
            let beforeSpike = spiky.offset(period: 1.0 / 60.0)
            spiky.record(seconds: 0.013)
            spiky.record(seconds: 0.013)
            precondition(spiky.offset(period: 1.0 / 60.0) < beforeSpike)
            let estBefore = spiky.currentEstimate
            spiky.record(seconds: 0); spiky.record(seconds: -0.01); spiky.record(seconds: .nan); spiky.record(seconds: .infinity)
            precondition(spiky.currentEstimate == estBefore)
            precondition(spiky.offset(period: 0) == 0 && spiky.offset(period: .nan) == 0)
        }

        // 6. WriteTimingCache LRU 동작 검증
        do {
            let cache = WriteTimingCache(capacity: 3)
            let a = cache.timing(forKey: "com.app.a"); a.record(seconds: 0.005)
            let b = cache.timing(forKey: "com.app.b"); b.record(seconds: 0.009)
            let c = cache.timing(forKey: "com.app.c"); c.record(seconds: 0.012)
            precondition(cache.count == 3)
            // a를 다시 접근해 MRU로 승격 -> d 추가 시 가장 오래된 b만 제거되어야 함
            precondition(cache.timing(forKey: "com.app.a") === a)
            let d = cache.timing(forKey: "com.app.d"); d.record(seconds: 0.003)
            precondition(cache.count == 3)
            precondition(cache.timing(forKey: "com.app.a") === a)
            precondition(cache.timing(forKey: "com.app.c") === c)
            precondition(cache.timing(forKey: "com.app.d") === d)
            // b는 제거됐으므로 새로 생성되어야 함
            let bNew = cache.timing(forKey: "com.app.b")
            precondition(bNew !== b && bNew.currentEstimate == nil)
        }

        // 7. 콜드 첫 프레임 위상 정렬(coldStart=true vs false) 및 revertEmit 복구 검증
        do {
            let p60 = 1.0 / 60.0
            let fast = WriteTiming()
            for _ in 0..<6 { fast.record(seconds: 0.002) }

            // 콜드 스타트 빠른 앱: 첫 프레임은 다음 vsync 직전(>= 0.85*period, < period - 1.5ms), 두 번째 프레임부터 기본 offset
            var cold = FrameClock(start: 10.0, duration: 0.24, maximumFPS: 60, timing: fast, coldStart: true)
            let cf1 = cold.sample(timestamp: 10.0, target: 10.0 + p60)!
            let cf2 = cold.sample(timestamp: 10.0 + p60, target: 10.0 + 2 * p60)!
            let firstOff = cf1.sendAt - 10.0
            let secondOff = cf2.sendAt - (10.0 + p60)
            precondition(firstOff >= p60 * 0.85 && firstOff <= p60 - 0.0017, "Unexpected cold first offset: \(firstOff)")
            precondition(abs(secondOff - WriteTiming.defaultOffset(period: p60)) < 0.0001)

            // 리타겟(coldStart=false): 첫 프레임도 기본 offset 사용
            var warm = FrameClock(start: 10.0, duration: 0.24, maximumFPS: 60, timing: fast, coldStart: false)
            let wf1 = warm.sample(timestamp: 10.0, target: 10.0 + p60)!
            precondition(abs((wf1.sendAt - 10.0) - WriteTiming.defaultOffset(period: p60)) < 0.0001)

            // 무거운 앱(pace.offset < normal*0.85): 콜드여도 첫 프레임을 뒤로 미루지 않음
            let heavy = WriteTiming()
            for _ in 0..<6 { heavy.record(seconds: 0.011) }
            var coldHeavy = FrameClock(start: 10.0, duration: 0.24, maximumFPS: 60, timing: heavy, coldStart: true)
            let hf1 = coldHeavy.sample(timestamp: 10.0, target: 10.0 + p60)!
            precondition(abs((hf1.sendAt - 10.0) - heavy.offset(period: p60)) < 0.0001)

            // stride=2에서 sendAt 직전 busy로 revertEmit() 호출 시, 다음 틱에서 즉시 재개해야 함
            let p120 = 1.0 / 120.0
            var rev = FrameClock(start: 0.0, duration: 0.15, maximumFPS: 120, timing: heavy, coldStart: false)
            precondition(rev.sample(timestamp: 0, target: p120) != nil)          // tick 0 발행
            precondition(rev.sample(timestamp: p120, target: 2 * p120) == nil)  // tick 1 분주 대기
            precondition(rev.sample(timestamp: 2 * p120, target: 3 * p120) != nil) // tick 2 예정
            rev.revertEmit()                                                     // sendAt에서 busy -> 되돌림
            precondition(rev.sample(timestamp: 3 * p120, target: 4 * p120) != nil, "revertEmit must allow immediate retry on next tick")

            // 8. phaseAlign=false (단일 속성 리사이즈·끌기 복원): offset=0 즉시 전송 + 백프레셔·stride 분주는 정상 작동
            var paceOnly = FrameClock(start: 20.0, duration: 0.24, maximumFPS: 60, timing: fast, coldStart: true, phaseAlign: false)
            let po1 = paceOnly.sample(timestamp: 20.0, target: 20.0 + p60)!
            precondition(po1.sendAt == 20.0, "phaseAlign=false must send at offset 0, got \(po1.sendAt - 20.0)")
            precondition(!paceOnly.shouldDeferBusyCheck)
            precondition(paceOnly.sample(timestamp: 20.0 + p60, target: 20.0 + 2 * p60, writerBusy: true) == nil)

            // 무거운 앱에서도 phaseAlign=false는 offset=0 + stride=2 분주를 유지해야 함
            var paceHeavy = FrameClock(start: 0.0, duration: 0.20, maximumFPS: 120, timing: heavy, coldStart: true, phaseAlign: false)
            let ph0 = paceHeavy.sample(timestamp: 0, target: p120)!
            precondition(ph0.sendAt == 0)
            precondition(paceHeavy.sample(timestamp: p120, target: 2 * p120) == nil)
            let ph2 = paceHeavy.sample(timestamp: 2 * p120, target: 3 * p120)!
            precondition(ph2.sendAt == 2 * p120)
        }

        print("FrameClockTests PASSED")
    }
}
