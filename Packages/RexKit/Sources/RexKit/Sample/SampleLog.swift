import Foundation

/// A program that only prints: the sample's dev server. Its log is drawn once; typing into it
/// does nothing, as a server that reads no keys.
@MainActor
final class SampleLog: SampleProgram {
    private let lines: [String]
    let process: String
    let title: String
    let status: SampleStatus? = nil
    var animating: Bool { false }

    init(process: String, title: String, lines: [String]) {
        self.process = process
        self.title = title
        self.lines = lines
    }

    func start(_ screen: SampleScreen) {
        screen.update(commit: lines.map(SampleLine.init), live: [], cursor: nil)
    }

    func input(_ keys: [SampleKey], _ screen: SampleScreen) {}
    func tick(_ screen: SampleScreen) {}
    func clear(_ screen: SampleScreen) { screen.clear(live: [], cursor: nil) }
}
