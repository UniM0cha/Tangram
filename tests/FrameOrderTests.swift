// swiftc src/FrameOrder.swift tests/FrameOrderTests.swift -o /tmp/frame-order-tests && /tmp/frame-order-tests
import CoreGraphics

@main
struct FrameOrderTests {
    static func main() {
        let bounds = CGRect(x: 0, y: 38, width: 1710, height: 1074)
        let from = CGRect(x: 155, y: 75, width: 1400, height: 1000)
        let left = CGRect(x: 0, y: 38, width: 855, height: 1074)
        let right = left.offsetBy(dx: 855, dy: 0)
        precondition(FrameOrder.plan(from: from, to: left, bounds: bounds) == .moveFirst)
        precondition(FrameOrder.plan(from: from, to: right, bounds: bounds) == .via(CGPoint(x: 155, y: 38)))
        precondition(FrameOrder.plan(from: left, to: from, bounds: bounds) == .resizeFirst)
        precondition(FrameOrder.plan(from: from, to: left, bounds: nil) == .resizeFirst)
        let inside = CGRect(x: 170, y: 70, width: 1200, height: 900)
        precondition(FrameOrder.plan(from: from, to: inside, bounds: bounds) == .resizeFirst)
        precondition(FrameOrder.plan(from: from, to: inside, bounds: bounds, allowParallel: true) == .parallel)
        precondition(FrameOrder.plan(from: from, to: inside, bounds: nil, allowParallel: true) == .resizeFirst)

        // 모든 중간 프레임이 화면 안에 있어야 한다. 보조 모니터의 음수 좌표도 확인한다.
        for dx: CGFloat in [0, -1710] {
            let screen = bounds.offsetBy(dx: dx, dy: 0)
            let frames = [bounds, from, left, right, CGRect(x: 855, y: 575, width: 855, height: 537)]
                .map { $0.offsetBy(dx: dx, dy: 0) }
            for a in frames {
                for b in frames {
                    let point: CGPoint
                    switch FrameOrder.plan(from: a, to: b, bounds: screen, allowParallel: true) {
                    case .parallel:
                        precondition(screen.contains(CGRect(origin: a.origin, size: b.size)))
                        precondition(screen.contains(CGRect(origin: b.origin, size: a.size)))
                        continue
                    case .moveFirst: point = b.origin
                    case .resizeFirst: point = a.origin
                    case .via(let p): point = p
                    }
                    precondition(screen.contains(CGRect(origin: point, size: a.size)))
                    precondition(screen.contains(CGRect(origin: point, size: b.size)))
                }
            }
        }

        // 중간 바 / 가운데 손잡이 드래그 시나리오: 오른쪽·아래 창 축소/확대 및 X증가·Y감소 교차 이동
        do {
            let rightHalf = CGRect(x: 855, y: 38, width: 855, height: 1074)
            let rightWider = CGRect(x: 755, y: 38, width: 955, height: 1074)
            let rightNarrower = CGRect(x: 955, y: 38, width: 755, height: 1074)
            // 화면 오른쪽 끝에 맞닿은 창이 커질 때는 moveFirst(잘림 방지), 줄어들 때는 resizeFirst
            precondition(FrameOrder.plan(from: rightHalf, to: rightWider, bounds: bounds, allowParallel: true) == .moveFirst)
            precondition(FrameOrder.plan(from: rightHalf, to: rightNarrower, bounds: bounds, allowParallel: true) == .resizeFirst)
            // 화면 안쪽에 여유가 있는 창이 이동+크기 변경할 때는 parallel
            let insetA = CGRect(x: 820, y: 50, width: 700, height: 900)
            let insetB = CGRect(x: 760, y: 50, width: 760, height: 900)
            precondition(FrameOrder.plan(from: insetA, to: insetB, bounds: bounds, allowParallel: true) == .parallel)
            // 가운데 손잡이: 오른쪽 위 칸이 X로 줄고 Y로 커질 때(오른쪽 끝·위 끝 고정)
            let trFrom = CGRect(x: 855, y: 38, width: 855, height: 537)
            let trTo = CGRect(x: 920, y: 38, width: 790, height: 610)
            let trPlan = FrameOrder.plan(from: trFrom, to: trTo, bounds: bounds, allowParallel: true)
            precondition(trPlan == .resizeFirst)
            // 오른쪽 아래 칸이 X로 늘고 Y로 줄어들 때(오른쪽 끝·아래 끝 고정) -> moveFirst/resizeFirst 모두 안전 확인
            let brFrom = CGRect(x: 855, y: 575, width: 855, height: 537)
            let brTo = CGRect(x: 790, y: 650, width: 920, height: 462)
            let brPlan = FrameOrder.plan(from: brFrom, to: brTo, bounds: bounds, allowParallel: true)
            switch brPlan {
            case .parallel:
                precondition(bounds.contains(CGRect(origin: brFrom.origin, size: brTo.size)))
                precondition(bounds.contains(CGRect(origin: brTo.origin, size: brFrom.size)))
            case .moveFirst:
                precondition(bounds.contains(CGRect(origin: brTo.origin, size: brFrom.size)))
            case .resizeFirst:
                precondition(bounds.contains(CGRect(origin: brFrom.origin, size: brTo.size)))
            case .via(let p):
                precondition(bounds.contains(CGRect(origin: p, size: brFrom.size)))
                precondition(bounds.contains(CGRect(origin: p, size: brTo.size)))
            }
        }
        print("FrameOrderTests PASSED")
    }
}
