/// What is known of a pane's data socket, and what follows from it: whether to ask the socket, whether the fence
/// goes up, whether its answer may lower it, and when the socket counts as dead (docs/terminal.md, The catch-up
/// fence).
///
/// Events only change what is known. `next` alone decides, and is asked after every event and at the time it
/// named. No timer, no socket and no clock here: `TerminalStream` has those.
struct SocketWatch {
    typealias Instant = ContinuousClock.Instant

    /// What the fence waits for the socket's answer after.
    enum Reason {
        /// The pane is back on show, or the control connection's pong is late: silence soon says that the socket
        /// is dead. Else it has just worked.
        case wake
        /// A WELCOME, or the end of a snapshot or a screen read.
        case stream
        /// A control connection that was lost and is back.
        case reconnect
        /// Typed text that nothing came after, or the return of a pane whose socket was silent.
        case silence
    }

    /// What is asked of the socket with the fence up, until a pong answers it.
    struct Question {
        let reason: Reason
        /// When it began, and how many messages had come then. The next reason goes on with it, but for a return.
        let began: Instant, messages: UInt64
        /// It was asked after typed text: nothing makes its time shorter, and it lasts while the socket's bytes come.
        let isTyped: Bool
        /// The control connection's word on a return.
        var word: Word
        /// How often it was asked again because the pong was old.
        var repeats = 0
    }
    /// It is to come before anything is judged, it has just come, or nobody waits for it.
    enum Word { case due, given, none }

    /// The times that depend on the link and the connection, as they are now: the silence that a checked socket may
    /// keep if it just worked, if it was out of sight, and then once the control connection has answered; and a
    /// snapshot's, nil when none is on its way.
    struct Limits {
        let patience: Duration, wake: Duration, grace: Duration, history: Duration?
    }

    enum Step: Equatable {
        /// Nothing to do, and nothing to wait for, or not before this time.
        case nothing, wait(Instant)
        /// A ping leaves now. The fence goes up, and a ping of its own follows.
        case ping, fence
        case drop
    }

    /// How many typed texts have left and aren't answered, also over the end of a socket; and how many messages had
    /// come as the last one left.
    private var textsOut = 0, messagesThen: UInt64 = 0
    /// When typed text was answered that nothing came after, and that no ping asks about yet. Once one does, it stays
    /// until that one's pong.
    private(set) var answered: Instant?
    private(set) var question: Question?
    /// The pings without a pong, oldest first, with the messages that had come.
    private var pings: [(number: Int, left: Instant, messages: UInt64)] = []
    /// The number of the last ping, and of the first one whose pong counts: what left before says nothing of a later
    /// question, or of text that was answered since. And of the first one that measures this route: an
    /// older one may have gone another way, or waited until somebody read.
    private var sent = 0, counts = 0, measures = 0
    /// When the socket counts as dead, unless more came by then than this, here or on a connection that all sockets
    /// share.
    private var deadline: (at: Instant, messages: UInt64, beside: UInt64)?
    /// A ping failed, and so did the socket: its reader has until then to say so.
    private var gone: Instant?
    /// It was dropped, and its reader will hear so.
    var isOver = false
    /// Nobody reads, or the app is in the background: nothing is asked and nothing judged. `beginAnew` follows the end.
    var isPaused = false
    private(set) var isAway = false
    private var messages: UInt64 = 0, beside: UInt64 = 0
    /// When the socket last showed that it lives, or judging it began anew.
    private(set) var lastSign: Instant = .now
    /// The link's own round trip: the shortest time a pong of this socket took on this route.
    private var shortest: Duration?

    /// How much longer than the link's round trip a pong may take with output in front of it, before it is old, as
    /// the program wrote on meanwhile; and before any pong was measured. It is asked for again, so often at most.
    private static let late: Duration = .milliseconds(150), lateFirst: Duration = .milliseconds(300), mostRepeats = 2
    /// The end of a question however alive its socket is. Not of one after typed text: its pong can be behind
    /// minutes of output.
    static let life: Duration = .seconds(60)
    /// How often a socket is asked again whose bytes come and whose pong doesn't.
    static let again: Duration = .seconds(10)

    /// How long answered text, and then its ping, may go without an answer before the next step: a program answers
    /// a key within a round trip, or not at all.
    private var reply: Duration { max(.seconds(3), (shortest ?? .zero) * 6) }
    /// Nothing leaves while a pong could only come behind a message that nobody reads, nor in the background.
    var mayAsk: Bool { !isPaused && !isAway && !isOver }
    /// Something is asked, or will be.
    var isOpen: Bool { question != nil || answered != nil || !pings.isEmpty || gone != nil }
    private var isTyped: Bool { answered != nil || question?.isTyped == true }
    /// A ping has left whose pong counts.
    private var isAsked: Bool { sent >= counts }

    /// Output came for this long since the question began, and its pong didn't.
    func isFlooded(for time: Duration, _ now: Instant) -> Bool {
        question.map { messages != $0.messages && now - $0.began >= time } ?? false
    }

    // MARK: Events

    /// Another socket, or none. What was typed, and whether anyone reads, goes on. None opens in the background.
    mutating func socketChanged() {
        var new = SocketWatch()
        (new.textsOut, new.isPaused, new.sent) = (textsOut, isPaused, sent)
        self = new
    }

    /// The fence went up for `reason`. Only a ping from now on answers that.
    mutating func ask(_ reason: Reason, _ now: Instant, wordIsDue: Bool = false) {
        let typed = isTyped || reason == .silence, goesOn = reason == .wake ? nil : question
        // A socket that nobody typed at has the whole time of the new question. So has any after the background,
        // unless the control connection is to speak first.
        if !typed || isAway && !wordIsDue { deadline = nil }
        // One that waited for its word had its time until now.
        question = Question(reason: reason, began: goesOn?.began ?? now, messages: goesOn?.messages ?? messages, isTyped: typed,
                            word: wordIsDue ? .due : question?.word == .due ? .given : .none)
        counts = sent + 1
        guard reason == .wake, isAway else { return }
        isAway = false
        lastSign = now
    }

    /// The control connection has answered after the background.
    mutating func wordCame(_ now: Instant) {
        guard question?.word == .due else { return }
        question?.word = .given
        lastSign = now
    }

    mutating func textLeft() {
        textsOut += 1
        messagesThen = messages
    }

    /// The next one may have left by now: who types on without a pause is to learn of a dead socket too. Only the
    /// pieces of one long text (`isPiece`) wait for the answer to its last.
    mutating func textEnded(delivered: Bool, isPiece: Bool = false, _ now: Instant) {
        textsOut -= 1
        if delivered, messages == messagesThen, !isPiece || textsOut == 0 {
            // From here on the socket has the time of typed text.
            if !isTyped { deadline = nil }
            // Where a ping already asks about earlier text, this one waits for its own.
            if answered == nil || isAsked && !pings.isEmpty { answered = now }
        }
        guard textsOut == 0 else { return }
        // What the text does to the screen comes behind its answer. Text that never arrived does nothing, so a ping
        // that is out still counts.
        if delivered || !pings.contains(where: { $0.number >= counts }) { counts = sent + 1 }
    }

    /// A message or a WELCOME came. A fence that is up still waits for the pong behind it.
    mutating func came(_ now: Instant) {
        messages += 1
        lastSign = now
        answered = nil
        if question == nil { (pings, deadline) = ([], nil) }
    }

    /// A ping is to leave. Returns its number.
    mutating func pinged(_ now: Instant) -> Int {
        sent += 1
        pings.append((sent, now, messages))
        return sent
    }

    /// Its turn has come, a moment later. False if it may not leave any more; what it was for then asks anew.
    mutating func leaves(_ number: Int) -> Bool {
        if !mayAsk { counts = sent + 1 }
        return mayAsk && pings.contains { $0.number == number }
    }

    /// The pong of this ping is here. Returns what it answers: the fence may go down. `isWhole`: the stream runs,
    /// with no snapshot and no screen read under way.
    mutating func ponged(_ number: Int, _ now: Instant, isWhole: Bool) -> Reason? {
        guard let i = pings.firstIndex(where: { $0.number == number }) else { return nil }
        let ping = pings[i], took = now - ping.left, isBehindOutput = ping.messages != messages
        let isLate = took > (shortest.map { $0 + Self.late } ?? Self.lateFirst)
        pings.removeFirst(i + 1)
        lastSign = now
        deadline = nil
        question?.word = .none
        if number >= measures, !isPaused, !isBehindOutput || took < shortest ?? .zero { shortest = min(shortest ?? took, took) }
        guard number >= counts else { return nil }
        if let open = question {
            // What the text does to the screen comes behind its answer, which asks anew.
            if textsOut > 0 { return nil }
            if isWhole, isBehindOutput, isLate, open.repeats < Self.mostRepeats {
                question?.repeats += 1
                counts = number + 1
                return nil
            }
        }
        defer { (question, answered, pings) = (nil, nil, []) }
        return question?.reason
    }

    /// This ping failed, and the socket with it. Nothing renews the time its reader has. False: nobody asked.
    mutating func failed(_ number: Int, until end: Instant) -> Bool {
        guard pings.contains(where: { $0.number == number }) else { return false }
        gone = gone ?? end
        return true
    }

    mutating func routeChanged() { (shortest, measures) = (nil, sent + 1) }

    /// The app went to the background. What the socket says there says nothing of the return, which asks again.
    mutating func wentAway() {
        (isAway, gone, pings, counts) = (true, nil, [], sent + 1)
    }

    /// Reading goes on, or the app is back and nobody has asked for it: the time until now was no silence.
    mutating func beginAnew(_ now: Instant) {
        isAway = false
        lastSign = now
        deadline = nil
        measures = sent + 1
        guard question == nil, answered != nil else { return }
        (answered, pings, counts) = (now, [], sent + 1)
    }

    // MARK: What follows

    /// What to do now. Asked again after each step but the last. `beside`: what a connection that all sockets share
    /// has brought so far.
    mutating func next(_ now: Instant, _ limits: Limits, beside heard: UInt64) -> Step {
        guard !isAway, !isOver, gone != nil || !isPaused else { return .nothing }
        if heard != beside, limits.history != nil { lastSign = now }
        beside = heard
        if gone == nil, question != nil, !isAsked, textsOut == 0 || pings.isEmpty { return .ping }
        judge(now, limits)
        // What ends the socket, then what asks it.
        var ends = [gone].compactMap { $0 }, asks: [Instant] = []
        if gone == nil, question?.word != .due { ends = [deadline?.at, limits.history.map { lastSign + $0 }].compactMap { $0 } }
        isOver = ends.contains { now >= $0 }
        if isOver { return .drop }
        if gone == nil, limits.history == nil {
            if question != nil {
                // Its bytes come, and a pong can be lost.
                if let last = pings.last, last.messages != messages { asks.append(last.left + Self.again) }
            } else if let answered {
                if let first = pings.first {
                    asks.append(first.left + reply)
                    if now >= first.left + reply {
                        ask(.silence, now)
                        return .fence
                    }
                }
                if !isAsked || pings.isEmpty { asks.append(answered + reply) }
            }
        }
        if asks.contains(where: { now >= $0 }) { return .ping }
        return (ends + asks).min().map { .wait($0) } ?? .nothing
    }

    /// Sets the deadline of the first ping that is out, and a new one where the last has passed and something came.
    private mutating func judge(_ now: Instant, _ limits: Limits) {
        guard !pings.isEmpty else { return deadline = nil }
        let word = question?.word ?? Word.none
        guard word != .due else { return }
        let end = question.map { $0.began + Self.life }, least = word == .given ? limits.grace : limits.wake
        if let old = deadline, word == .none {
            let cameHere = messages != old.messages, came = cameHere || beside != old.beside
            guard now >= old.at, isTyped && cameHere || came && end.map({ now < $0 }) ?? true else { return }
        }
        var at = now + (question?.reason == .wake && !isTyped ? least : limits.patience)
        if !isTyped { at = min(at, end ?? at) }
        // The word on a return never shortens the time of typed text.
        if word == .given, isTyped, let old = deadline { at = max(old.at, now + least) }
        deadline = (at, messages, beside)
        question?.word = .none
    }
}
