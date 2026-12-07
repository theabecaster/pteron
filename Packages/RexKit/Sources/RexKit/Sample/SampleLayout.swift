import CoreGraphics
import Foundation

/// A window's layout tree in the sample, with the operations Rex runs on it. Directions are
/// Rex's: `horizontal` puts the two sides next to each other, `vertical` one above the other.
indirect enum SampleLayout: Equatable, Sendable {
    case leaf(String)
    case split(id: String, direction: String, ratio: Double, before: SampleLayout, after: SampleLayout)

    var leaves: [String] {
        switch self {
        case .leaf(let id): return [id]
        case .split(_, _, _, let b, let a): return b.leaves + a.leaves
        }
    }

    func contains(_ block: String) -> Bool { leaves.contains(block) }

    /// Each block's rect, as fractions of the window.
    func rects(in r: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [String: CGRect] {
        switch self {
        case .leaf(let id): return [id: r]
        case .split(_, let dir, let ratio, let b, let a):
            let (rb, ra) = Self.divide(r, direction: dir, ratio: ratio)
            return b.rects(in: rb).merging(a.rects(in: ra)) { x, _ in x }
        }
    }

    static func divide(_ r: CGRect, direction: String, ratio: Double) -> (CGRect, CGRect) {
        if direction == "vertical" {
            let h = r.height * ratio
            return (CGRect(x: r.minX, y: r.minY, width: r.width, height: h),
                    CGRect(x: r.minX, y: r.minY + h, width: r.width, height: r.height - h))
        }
        let w = r.width * ratio
        return (CGRect(x: r.minX, y: r.minY, width: w, height: r.height),
                CGRect(x: r.minX + w, y: r.minY, width: r.width - w, height: r.height))
    }

    /// The layout as `session.view` sends it: every node with its `rect`.
    func json(in r: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> JSONObject {
        let rect = [r.minX, r.minY, r.width, r.height].map { ($0 * 10_000).rounded() / 10_000 }
        switch self {
        case .leaf(let id):
            return ["block_id": id, "rect": rect]
        case .split(let id, let dir, let ratio, let b, let a):
            let (rb, ra) = Self.divide(r, direction: dir, ratio: ratio)
            return ["rect": rect, "split": [
                "split_id": id, "direction": dir, "ratio": ratio,
                "before": b.json(in: rb), "after": a.json(in: ra),
            ] as JSONObject]
        }
    }

    /// `block` split beside `anchor`: after it (right or below) or before it.
    func inserting(_ block: String, at anchor: String, direction: String, before: Bool, ratio: Double, splitID: String) -> SampleLayout? {
        switch self {
        case .leaf(let id):
            guard id == anchor else { return nil }
            let new = SampleLayout.leaf(block)
            return before ? .split(id: splitID, direction: direction, ratio: ratio, before: new, after: self)
                : .split(id: splitID, direction: direction, ratio: ratio, before: self, after: new)
        case .split(let id, let dir, let r, let b, let a):
            if let nb = b.inserting(block, at: anchor, direction: direction, before: before, ratio: ratio, splitID: splitID) {
                return .split(id: id, direction: dir, ratio: r, before: nb, after: a)
            }
            if let na = a.inserting(block, at: anchor, direction: direction, before: before, ratio: ratio, splitID: splitID) {
                return .split(id: id, direction: dir, ratio: r, before: b, after: na)
            }
            return nil
        }
    }

    /// The tree without `block`: its sibling takes its parent's place. Nil when it was the only
    /// block.
    func removing(_ block: String) -> SampleLayout? {
        switch self {
        case .leaf(let id): return id == block ? nil : self
        case .split(let id, let dir, let r, let b, let a):
            guard contains(block) else { return self }
            let nb = b.removing(block), na = a.removing(block)
            guard let nb else { return na }
            guard let na else { return nb }
            return .split(id: id, direction: dir, ratio: r, before: nb, after: na)
        }
    }

    /// The tree with blocks `x` and `y` trading places.
    func swapping(_ x: String, _ y: String) -> SampleLayout {
        switch self {
        case .leaf(let id): return .leaf(id == x ? y : id == y ? x : id)
        case .split(let id, let dir, let r, let b, let a):
            return .split(id: id, direction: dir, ratio: r, before: b.swapping(x, y), after: a.swapping(x, y))
        }
    }

    /// Sets the ratio of the split between `before` (the last block of its first side) and
    /// `after` (the first block of its second side). Nil when there is no such split.
    func resizing(direction: String, before: String, after: String, ratio: Double) -> SampleLayout? {
        guard case .split(let id, let dir, let r, let b, let a) = self else { return nil }
        if dir == direction, b.leaves.last == before, a.leaves.first == after {
            return .split(id: id, direction: dir, ratio: ratio, before: b, after: a)
        }
        if let nb = b.resizing(direction: direction, before: before, after: after, ratio: ratio) {
            return .split(id: id, direction: dir, ratio: r, before: nb, after: a)
        }
        if let na = a.resizing(direction: direction, before: before, after: after, ratio: ratio) {
            return .split(id: id, direction: dir, ratio: r, before: b, after: na)
        }
        return nil
    }
}
