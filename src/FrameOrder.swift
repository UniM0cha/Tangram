import CoreGraphics

enum FrameOrder: Equatable {
    case moveFirst, resizeFirst, via(CGPoint), parallel

    // AX는 위치와 크기를 따로 쓴다. 폭과 높이가 반대 방향으로 변하면
    // 면적만으로는 어느 중간 프레임이 화면 밖으로 나갈지 알 수 없다.
    static func plan(from: CGRect, to: CGRect, bounds: CGRect?, allowParallel: Bool = false) -> Self {
        let fallback: Self = to.width * to.height >= from.width * from.height ? .moveFirst : .resizeFirst
        guard let bounds, bounds.contains(from), bounds.contains(to) else { return fallback }

        let canMove = bounds.contains(CGRect(origin: to.origin, size: from.size))
        let canResize = bounds.contains(CGRect(origin: from.origin, size: to.size))
        if canMove && canResize { return allowParallel ? .parallel : fallback }
        if canMove { return .moveFirst }
        if canResize { return .resizeFirst }

        // 두 순서 모두 잘릴 때만, 커질 축의 위치를 먼저 맞추고 나머지 축은 크기 변경 뒤 옮긴다.
        return .via(CGPoint(x: to.width > from.width ? to.minX : from.minX,
                            y: to.height > from.height ? to.minY : from.minY))
    }
}
