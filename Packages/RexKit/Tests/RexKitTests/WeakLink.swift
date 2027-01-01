import Foundation
@testable import RexKit

/// What a link does to bytes.
struct LinkShape {
    /// Seconds from one end to the other, without the time the bytes take.
    var oneWay: Double
    /// Bytes a second, each way, shared by everything on the link.
    var rate: Double
    /// The share of segments that are lost, picked by a generator with a fixed seed.
    var loss: Double = 0
    var seed: UInt64 = 1
    var segment = 1200

    var roundTrip: Double { 2 * oneWay }
    /// How long a sender waits before it sends a segment again that nothing else said was lost.
    var resendWait: Double { max(1, 2 * roundTrip) }

    /// One bar of mobile data, without its loss: what a test loses it names, or it sets `loss`.
    static let weak = LinkShape(oneWay: 0.7, rate: 8192)
    static let good = LinkShape(oneWay: 0.02, rate: 2 * 1024 * 1024)
    /// "3G" of Apple's Network Link Conditioner, down: 100 ms each way and 780 kbit/s.
    static let threeG = LinkShape(oneWay: 0.1, rate: 97_500)
    /// A computer in the same house.
    static let near = LinkShape(oneWay: 0.0025, rate: 20 * 1024 * 1024)

    func losing(_ share: Double, seed: UInt64 = 1) -> LinkShape {
        var s = self
        s.loss = share
        s.seed = seed
        return s
    }
}

/// A link on a test's clock: one queue each way, through which every TCP connection (`WeakFlow`)
/// sends its segments in turn.
///
/// What it leaves out: TCP's congestion window. At `weak`'s rate one round trip holds about ten
/// segments, TCP's first window, so without loss a real sender keeps the link as full as this one.
/// With loss a real one slows down, which this one doesn't: it flatters a link that loses much.
@MainActor
final class WeakLink {
    enum Way: Int { case up, down }

    let clock: FakeControlClock
    /// A test may change it: the phone moved.
    var shape: LinkShape
    /// From now on nothing arrives, either way, and nobody is told.
    var isOut = false
    /// For as long as this lasts all that is sent is lost, and each sender tries again as TCP does: a radio
    /// that is gone for a while.
    var losesAll = false
    private var random: SplitMix64
    private var pipes = [Pipe(), Pipe()]

    @MainActor
    private final class Pipe {
        /// Who has something to send, the next one first.
        var turns: [WeakFlow.Lane] = []
        var busy = false
    }

    init(clock: FakeControlClock, shape: LinkShape) {
        self.clock = clock
        self.shape = shape
        random = SplitMix64(state: shape.seed)
    }

    var time: Double { clock.now.timeIntervalSinceReferenceDate }
    private let began = ContinuousClock.now
    /// The same time on the clock that streams and sockets tell it by.
    var instant: ContinuousClock.Instant { began + .seconds(time) }

    fileprivate func wants(_ lane: WeakFlow.Lane) {
        let pipe = pipes[lane.way.rawValue]
        if !pipe.turns.contains(where: { $0 === lane }) { pipe.turns.append(lane) }
        send(on: pipe)
    }

    private func send(on pipe: Pipe) {
        guard !pipe.busy, !isOut else { return }
        while !pipe.turns.isEmpty {
            let lane = pipe.turns.removeFirst()
            guard let segment = lane.next() else { continue }
            pipe.busy = true
            clock.afterQuietly(Double(segment.size) / shape.rate) { [self] in
                pipe.busy = false
                lane.left(segment, lost: loses(segment, of: lane))
                // Its next turn comes after everyone who waits.
                pipe.turns.removeAll { $0 === lane }
                wants(lane)
                return false
            }
            return
        }
    }

    private func loses(_ segment: WeakFlow.Segment, of lane: WeakFlow.Lane) -> Bool {
        if losesAll || segment.sends == 1 && lane.loses.contains(segment.number) { return true }
        return shape.loss > 0 && Double(random.below(1_000_000)) < shape.loss * 1_000_000
    }
}

/// One TCP connection: its bytes arrive in order, each way. A lost segment is a delay, for itself
/// and for everything behind it on this connection.
@MainActor
final class WeakFlow {
    @MainActor
    final class Segment {
        let number: Int, size: Int
        let arrived: (@MainActor () -> Void)?
        /// How often it was sent.
        var sends = 0
        /// Segments of its connection that were sent after it was lost.
        var later = 0
        var waitsForResend = false

        init(number: Int, size: Int, arrived: (@MainActor () -> Void)?) {
            self.number = number
            self.size = size
            self.arrived = arrived
        }
    }

    @MainActor
    final class Lane {
        let way: WeakLink.Way
        private unowned let link: WeakLink
        /// The segments, by number from 0, that are lost the first time.
        var loses: Set<Int> = []
        /// The next segment of this side is lost once.
        func loseNext() { loses.insert(numbered) }
        /// Nothing more leaves on this side, and nobody is told.
        var isStuck = false { didSet { if !isStuck { link.wants(self) } } }
        /// Bytes that arrived in order.
        private(set) var heard: UInt64 = 0
        private(set) var numbered = 0
        private var fresh: [Segment] = []
        private var again: [Segment] = []
        private var lost: [Segment] = []
        /// Arrived, by number, and waiting for one before it.
        private var early: [Int: Segment] = [:]
        private var expected = 0

        init(way: WeakLink.Way, link: WeakLink) {
            self.way = way
            self.link = link
        }

        func send(_ bytes: Int, arrived: @escaping @MainActor () -> Void) {
            var left = max(1, bytes)
            while left > 0 {
                let size = min(left, link.shape.segment)
                left -= size
                fresh.append(Segment(number: numbered, size: size, arrived: left == 0 ? arrived : nil))
                numbered += 1
            }
            link.wants(self)
        }

        /// The sender is gone: what has not left never does.
        func drop() {
            fresh = []
            again = []
            lost = []
        }

        fileprivate func next() -> Segment? {
            guard !isStuck else { return nil }
            let segment = !again.isEmpty ? again.removeFirst() : !fresh.isEmpty ? fresh.removeFirst() : nil
            segment?.sends += 1
            return segment
        }

        fileprivate func left(_ segment: Segment, lost isLost: Bool) {
            for l in lost where l.waitsForResend && l.sends == 1 {
                l.later += 1
                // The third one after it tells the sender, one round trip later.
                if l.later == 3 { link.clock.after(link.shape.roundTrip) { [weak self] in self?.resend(l, of: 1) } }
            }
            guard isLost else {
                link.clock.afterQuietly(link.shape.oneWay) { [weak self] in self?.arrive(segment) ?? false }
                return
            }
            segment.waitsForResend = true
            lost.append(segment)
            let sends = segment.sends
            link.clock.after(link.shape.resendWait * pow(2, Double(sends - 1))) { [weak self] in self?.resend(segment, of: sends) }
        }

        private func resend(_ segment: Segment, of sends: Int) {
            guard segment.waitsForResend, segment.sends == sends, let i = lost.firstIndex(where: { $0 === segment }) else { return }
            lost.remove(at: i)
            segment.waitsForResend = false
            again.append(segment)
            link.wants(self)
        }

        /// Whether that brought a whole message, or more than one.
        private func arrive(_ segment: Segment) -> Bool {
            guard !link.isOut else { return false }
            var told = false
            early[segment.number] = segment
            while let s = early.removeValue(forKey: expected) {
                expected += 1
                heard += UInt64(s.size)
                s.arrived?()
                told = told || s.arrived != nil
            }
            return told
        }
    }

    let up: Lane, down: Lane

    init(_ link: WeakLink) {
        up = Lane(way: .up, link: link)
        down = Lane(way: .down, link: link)
    }
}
