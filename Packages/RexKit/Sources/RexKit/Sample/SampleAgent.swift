import Foundation

/// A coding agent in a sample pane, played from a script. It works (a spinner), asks (a
/// question with numbered choices, or for permission), or waits for what is typed. Return with
/// text, or a choice at a question, makes it work for a few seconds and answer.
///
/// The script moves only on `tick`, which the pane calls while its data socket is open. What is
/// typed while nobody streams the pane (Enter from the watch) is played to its end at once.
@MainActor
final class SampleAgent: SampleProgram {
    /// Work shown with a spinner, then lines added to the transcript.
    struct Step: Sendable {
        var spinner: String
        var seconds: Double
        var commit: [String]
    }

    /// A question at the end of a run: a header, numbered choices and a run for each.
    struct Question: Sendable {
        /// `question` or `permission`: what the agent waits for.
        var kind: String
        var msg: String
        var header: [String]
        var choices: [String]
        var answers: [Run]
    }

    /// What a run ends in.
    enum End: Sendable {
        case ask(Question)
        /// Finished, with the status's message.
        case done(String)
    }

    /// A stretch of work: its status message, its steps and its end.
    struct Run: Sendable {
        var msg: String
        /// Seconds already worked when the run is first shown.
        var elapsed: Double = 0
        var steps: [Step]
        var end: End
    }

    private enum Phase {
        case working(Run, step: Int, ticks: Int)
        case asking(Question)
        case waiting
    }

    private var phase: Phase
    private(set) var status: SampleStatus?
    private var line = SampleInputLine()
    private let cwd: String
    /// The transcript the pane opens with.
    let transcript: [String]
    /// How it starts, as `init` got it.
    let opening: Start
    /// The canned answers to what is typed, in turn.
    let replies: [Run]
    private var nextReply = 0
    /// Ticks per second (`SamplePane.tickInterval`).
    static let rate = 10.0

    var process: String { "agent" }
    /// The pane's title: the task, as an agent titles its pane.
    let title: String
    var animating: Bool {
        if case .working = phase { return true }
        return false
    }

    /// Opens with `transcript`, then `start`: a run under way, a question, or a finished task
    /// (with the status `done`).
    init(cwd: String, title: String, transcript: [String], start: Start, replies: [Run]) {
        self.cwd = cwd
        self.title = title
        self.transcript = transcript
        opening = start
        self.replies = replies
        switch start {
        case .working(let run):
            phase = .working(run, step: 0, ticks: Int(run.elapsed * Self.rate))
            status = SampleStatus(state: "working", msg: run.msg)
        case .asking(let q):
            phase = .asking(q)
            status = SampleStatus(state: "blocked", msg: q.msg, kind: q.kind)
        case .done(let msg):
            phase = .waiting
            status = SampleStatus(state: "done", msg: msg)
        }
    }

    enum Start: Sendable {
        case working(Run)
        case asking(Question)
        case done(String)
    }

    func start(_ screen: SampleScreen) {
        screen.update(commit: transcript.map(SampleLine.init), live: live, cursor: cursor)
    }

    func clear(_ screen: SampleScreen) { screen.clear(live: live, cursor: cursor) }

    // MARK: Input

    func input(_ keys: [SampleKey], _ screen: SampleScreen) {
        var commit: [SampleLine] = []
        for key in keys {
            switch (phase, key) {
            case (.working, .interrupt), (.working, .escape), (.asking, .interrupt), (.asking, .escape):
                commit += [SampleLine("‹r›●‹/› Stopped. ‹k›Tell the agent what to do instead.‹/›"), .blank]
                phase = .waiting
                status = SampleStatus(state: "idle", msg: "Stopped")
            case (.asking(let q), .char(let c)) where line.text.isEmpty && c.wholeNumberValue.map({ (1...q.choices.count).contains($0) }) == true:
                commit += answer(q, choice: c.wholeNumberValue! - 1)
            case (.asking(let q), .enter):
                if line.text.isEmpty {
                    commit += answer(q, choice: 0)
                } else {
                    commit += submit()
                }
            case (.waiting, .enter):
                if !line.text.isEmpty { commit += submit() }
            case (.waiting, .interrupt):
                line.text = ""
            case (_, .char), (_, .backspace), (_, .clearLine):
                line.apply(key)
            default:
                break
            }
        }
        screen.update(commit: commit, live: live, cursor: cursor)
    }

    /// The choice at a question: said as the user's turn, then its run.
    private func answer(_ q: Question, choice: Int) -> [SampleLine] {
        let run = q.answers[min(choice, q.answers.count - 1)]
        begin(run)
        return [SampleLine("‹k››‹/› ‹b›\(q.choices[choice])‹/›"), .blank]
    }

    /// What was typed, as the user's turn, then the next canned answer.
    private func submit() -> [SampleLine] {
        let said = line.markup
        line.text = ""
        let run = replies.isEmpty ? Run(msg: "Done", steps: [], end: .done("Done")) : replies[nextReply % replies.count]
        nextReply += 1
        begin(run)
        return [SampleLine("‹k››‹/› ‹b›\(said)‹/›"), .blank]
    }

    private func begin(_ run: Run) {
        phase = .working(run, step: 0, ticks: Int(run.elapsed * Self.rate))
        status = SampleStatus(state: "working", msg: run.msg)
    }

    // MARK: Script

    func tick(_ screen: SampleScreen) {
        guard case .working(let run, let step, let ticks) = phase else { return }
        let t = ticks + 1
        let stepEnds = run.steps.prefix(step + 1).reduce(run.elapsed) { $0 + $1.seconds }
        guard step < run.steps.count else { return finish(run, screen) }
        if Double(t) / Self.rate >= stepEnds {
            phase = .working(run, step: step + 1, ticks: t)
            let lines = run.steps[step].commit.map(SampleLine.init) + [.blank]
            if step + 1 >= run.steps.count { return finish(run, screen, commit: lines) }
            screen.update(commit: lines, live: live, cursor: cursor)
        } else {
            phase = .working(run, step: step, ticks: t)
            screen.update(live: live, cursor: cursor)
        }
    }

    private func finish(_ run: Run, _ screen: SampleScreen, commit: [SampleLine] = []) {
        switch run.end {
        case .ask(let q):
            phase = .asking(q)
            status = SampleStatus(state: "blocked", msg: q.msg, kind: q.kind)
        case .done(let msg):
            phase = .waiting
            status = SampleStatus(state: "done", msg: msg)
        }
        screen.update(commit: commit, live: live, cursor: cursor)
    }

    // MARK: Drawing

    private static let spinner: [Character] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// The bottom of the pane: what the agent is doing or asks, then the input box.
    private var live: [SampleLine] {
        var top: [SampleLine] = []
        switch phase {
        case .working(let run, let step, let ticks):
            let frame = Self.spinner[ticks % Self.spinner.count]
            let label = step < run.steps.count ? run.steps[step].spinner : "Finishing up…"
            let seconds = Int(Double(ticks) / Self.rate)
            top = [SampleLine("‹y›\(frame)‹/› ‹b›\(label)‹/› ‹k›(\(seconds)s · esc to stop)‹/›"), .blank]
        case .asking(let q):
            top = q.header.map(SampleLine.init)
            for (i, c) in q.choices.enumerated() {
                top.append(SampleLine(i == 0 ? "  ‹c›› \(i + 1). \(c)‹/›" : "    \(i + 1). \(c)"))
            }
            top.append(.blank)
        case .waiting:
            break
        }
        return top + [.rule(), SampleLine("‹c››‹/› " + line.markup), .rule()]
    }

    private var cursor: (line: Int, col: Int) {
        (live.count - 2, SampleWidth.cells("› " + line.markup))
    }
}
