import Foundation
import Metal
import os
import QuartzCore

/// The moments of a launch, a pane's opening and a return, for the slow link benchmark
/// (scripts/bench/link). On with `-linkMarks YES` in Debug and the benchmark's `BENCH` build: each
/// mark is one line in `Documents/perf/link.jsonl`, `{"m":<name>,"t":<epoch ms>,"d":<detail>}`, on
/// the same clock as the proxy's log. Off it is one load and one branch, and a shipped app has none.
///
/// Only moments that no other measure has. `restored` and `current` are when the engine holds the
/// screen and when the fence is down, not frames: the frame follows within a refresh or two
/// (`PerfProbe` measures that part).
enum LinkMarks {
    #if DEBUG || BENCH
    private static let writer: Writer? = UserDefaults.standard.bool(forKey: "linkMarks") ? Writer() : nil

    #if DEBUG
    /// Tests listen here: a mark's name and detail, on the thread it is made on.
    static let heard = OSAllocatedUnfairLock<(@Sendable (String, String) -> Void)?>(initialState: nil)
    #endif

    static func mark(_ name: StaticString, _ detail: @autoclosure () -> String = "") {
        #if DEBUG
        if let heard = heard.withLock({ $0 }) { heard("\(name)", detail()) }
        #endif
        guard let writer else { return }
        writer.write(name, detail(), Date().timeIntervalSince1970 * 1000)
    }

    /// When this process began, from the kernel.
    static func process() {
        guard let writer, let up = LaunchSplashView.processUptime() else { return }
        writer.write("process", "", (Date().timeIntervalSince1970 - up) * 1000)
    }

    /// When the main thread is done with the turn it is in: `turn`.
    static func turnEnds() {
        guard writer != nil else { return }
        DispatchQueue.main.async { mark("turn") }
    }

    /// When the display shows `drawable`: a pane's first frame after it came into a window (`frame`), or the first of its
    /// restored screen (`seen`). The simulator has no such word, and the GPU's is taken there.
    static func shows(_ drawable: any CAMetalDrawable, _ commands: any MTLCommandBuffer, _ name: StaticString, _ pane: String) {
        guard writer != nil else { return }
        #if targetEnvironment(simulator)
        commands.addCompletedHandler { _ in mark(name, pane) }
        #else
        drawable.addPresentedHandler { d in
            // 0: a newer one took its place.
            let ago = d.presentedTime > 0 ? CACurrentMediaTime() - d.presentedTime : 0
            writer?.write(name, pane, (Date().timeIntervalSince1970 - ago) * 1000)
        }
        #endif
    }

    /// Marks come from the main thread and the feed queue; the lines are written on one queue.
    private final class Writer: Sendable {
        private let queue = DispatchQueue(label: "dev.pteron.linkmarks", qos: .utility)
        private let url: URL

        init() {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("perf")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appendingPathComponent("link.jsonl")
        }

        func write(_ name: StaticString, _ detail: String, _ at: Double) {
            let line = "{\"m\":\"\(name)\",\"t\":\(String(format: "%.1f", at)),\"d\":\"\(detail)\"}\n"
            queue.async { [url] in
                if let h = try? FileHandle(forWritingTo: url) {
                    defer { try? h.close() }
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data(line.utf8))
                } else {
                    try? Data(line.utf8).write(to: url)
                }
            }
        }
    }
    #else
    @inline(__always) static func mark(_ name: StaticString, _ detail: @autoclosure () -> String = "") {}
    @inline(__always) static func process() {}
    @inline(__always) static func turnEnds() {}
    #endif
}
