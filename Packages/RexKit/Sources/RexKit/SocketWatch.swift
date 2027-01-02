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
        /// Its end however alive the socket is. Not that of one after typed text: its pong can be behind minutes of
        /// output. Time in which nobody reads doesn't count.
        var ends: Instant
        /// It was asked after typed text: nothing makes its time shorter, and it lasts while the socket's bytes come.
        let isTyped: Bool
        /// What a return that isn't judged yet waits for.
        var word: Word
        /// How often it was asked again because the pong was old.
        var repeats = 0
    }
    /// The control connection's word is to come first, it has just come, or the return is judged without it. None: no
    /// return, or one that was judged.
    enum Word { case due, given, back, none }

    /// The times that depend on the link and the connection, as they are now: the silence that a checked socket may
    /// keep if it just worked, if it was typed at, if it was out of sight, and then once the control connection has
    /// answered; and a snapshot's, nil when none is on its way.
    struct Limits {
        let patience: Duration, typed: Duration, wake: Duration, grace: Duration, history: Duration?
    }

    enum Step: Equatable {
        /// Nothing to do, and nothing to wait for, or not before this time.
        case nothing, wait(Instant)
        /// A ping leaves now. The fence goes up, and a ping of its own follows.
        case ping, fence
        case drop
    }

    /// A typed text has left and isn't answered, also over the end of a socket: how many messages had come as it left.
    private var textOut: UInt64?
    /// When typed text was answered that nothing came after, and that no ping asks about yet. Once one does, it stays
    /// until that one's pong.
    private(set) var answered: Instant?
    private(set) var question: Question?
    /// The pings without a pong, oldest first, with the messages that had come.
    private var pings: [(number: Int, left: Instant, messages: UInt64)] = []
    /// The number of the last ping. Of the first one that asks about what is open now: of an older one only the pong is
    /// waited for. And of the first one whose pong counts: what left before says nothing of a later question, or of
    /// text that was answered since.
    private var sent = 0, since = 0, counts = 0
    /// Of the first one that measures this route: an older one may have gone another way, or waited until somebody read.
    private var measures = 0
    /// When the socket counts as dead, unless more came by then than this, here or on a connection that all sockets
    /// share.
    private var deadline: (at: Instant, messages: UInt64, beside: UInt64)?
    /// A ping failed, and so did the socket: its reader has until then to say so. Nothing else counts any more.
    private var gone: Instant?
    /// Nobody reads, since then, or the app is in the background: nothing is asked and nothing judged.
    private var paused: Instant?
    private(set) var isAway = false
    private var messages: UInt64 = 0, beside: UInt64 = 0
    /// When the socket itself last showed that it lives, by a message or a pong.
    private(set) var lastSign: Instant = .now
    /// Since when a snapshot is silent: that, or the moment from which its silence counts anew.
    private var quiet: Instant = .now
    /// The link's own round trip: the shortest time a pong of this socket took on this route.
    private var shortest: Duration?

    /// How much longer than the link's round trip a pong may take with output in front of it, before it is old, as
    /// the program wrote on meanwhile; and before any pong was measured. It is asked for again, so often at most.
    static let late: Duration = .milliseconds(150)
    private static let lateFirst: Duration = .milliseconds(300), mostRepeats = 2
    /// How long a question lasts at most (`Question.ends`).
    static let life: Duration = .seconds(60)
    /// How often a socket is asked again whose bytes come and whose pong doesn't.
    static let again: Duration = .seconds(10)
    /// So many pings wait for their pong at most. The next one leaves once one of them has it.
    static let mostOut = 4

    /// How long answered text, and then its ping, may go without an answer before the next step: a program answers
    /// a key within a round trip, or not at all.
    private var reply: Duration { max(.seconds(3), (shortest ?? .zero) * 6) }
    var isPaused: Bool { paused != nil }
    /// Nothing leaves while a pong could only come behind a message that nobody reads, nor in the background.
    var mayAsk: Bool { !isPaused && !isAway && gone == nil }
    /// Something is asked, or will be.
    var isOpen: Bool { question != nil || answered != nil || gone != nil }
    /// The pings that ask about what is open now.
    private var asking: ArraySlice<(number: Int, left: Instant, messages: UInt64)> { pings.drop { $0.number < since } }
    private var isFull: Bool { pings.count >= Self.mostOut }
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
        (new.textOut, new.paused, new.sent) = (textOut.map { _ in 0 }, paused, sent)
        self = new
    }

    /// The fence went up for `reason`. Only a ping from now on answers that.
    mutating func ask(_ reason: Reason, _ now: Instant, wordIsDue: Bool = false) {
        let typed = isTyped || reason == .silence, old = reason == .wake ? nil : question, isBack = reason == .wake && isAway
        // A socket that nobody typed at has the whole time of the new question.
        if !typed { deadline = nil }
        // One that waited for its word had its time until now.
        let word = wordIsDue ? .due : question?.word == .due ? .given : isBack ? .back : question?.word ?? Word.none
        question = Question(reason: reason, began: old?.began ?? now, messages: old?.messages ?? messages,
                            ends: old?.ends ?? now + Self.life, isTyped: typed, word: word)
        counts = sent + 1
        if isBack { (isAway, quiet) = (false, now) }
    }

    /// The control connection has answered after the background.
    mutating func wordCame(_ now: Instant) {
        guard question?.word == .due else { return }
        question?.word = .given
        quiet = now
    }

    mutating func textLeft() { textOut = messages }

    /// Said before the next one leaves. `isPiece`: the rest of the same long text follows, and its last answer is waited
    /// for.
    mutating func textEnded(delivered: Bool, isPiece: Bool = false, _ now: Instant) {
        if delivered, textOut == messages, !isPiece {
            // From here on the socket has the time of typed text.
            if !isTyped { deadline = nil }
            // Where a ping already asks about earlier text, this one waits for its own.
            if answered == nil || isAsked && !asking.isEmpty { answered = now }
        }
        textOut = nil
        // What the text does to the screen comes behind its answer.
        counts = sent + 1
    }

    /// What was asked until now is no answer to anything from here on.
    private mutating func forget() { (since, counts) = (sent + 1, sent + 1) }

    /// A message or a WELCOME came. A fence that is up still waits for the pong behind it.
    mutating func came(_ now: Instant) {
        messages += 1
        (lastSign, quiet, answered) = (now, now, nil)
        if question == nil { forget() }
    }

    /// A ping is to leave. Returns its number.
    mutating func pinged(_ now: Instant) -> Int {
        sent += 1
        pings.append((sent, now, messages))
        return sent
    }

    /// A ping leaves that asks nothing but a sign of life. Nil if it may not, or another one is out, whose pong is that.
    mutating func pingedForLife(_ now: Instant) -> Int? {
        guard mayAsk, pings.isEmpty else { return nil }
        defer { forget() }
        return pinged(now)
    }

    /// Its turn has come, a moment later. False if it may not leave any more: then it never was, and what it was for
    /// asks anew.
    mutating func leaves(_ number: Int) -> Bool {
        if mayAsk, number >= since { return true }
        pings.removeAll { $0.number == number }
        if !asking.contains(where: { $0.number >= counts }) { counts = sent + 1 }
        return false
    }

    /// The pong of this ping is here. Returns what it answers: the fence may go down. `isWhole`: the stream runs,
    /// with no snapshot and no screen read under way.
    mutating func ponged(_ number: Int, _ now: Instant, isWhole: Bool) -> Reason? {
        guard gone == nil, let i = pings.firstIndex(where: { $0.number == number }) else { return nil }
        let ping = pings[i], took = now - ping.left, isBehindOutput = ping.messages != messages
        let isLate = took > (shortest.map { $0 + Self.late } ?? Self.lateFirst)
        pings.removeFirst(i + 1)
        guard number >= since else { return nil }
        (lastSign, quiet) = (now, now)
        deadline = nil
        question?.word = .none
        if number >= measures, !isPaused, !isBehindOutput || took < shortest ?? .zero { shortest = min(shortest ?? took, took) }
        guard number >= counts else { return nil }
        if let open = question {
            // What the text does to the screen comes behind its answer, which asks anew.
            if textOut != nil { return nil }
            if isWhole, isBehindOutput, isLate, open.repeats < Self.mostRepeats {
                question?.repeats += 1
                counts = number + 1
                return nil
            }
        }
        let reason = question?.reason
        (question, answered) = (nil, nil)
        forget()
        return reason
    }

    /// This ping failed, and the socket with it. Nothing renews the time its reader has. False: nobody asked.
    mutating func failed(_ number: Int, until end: Instant) -> Bool {
        guard asking.contains(where: { $0.number == number }) else { return false }
        gone = gone ?? end
        return true
    }

    /// The stream's own start took no longer than a ping would: what a first pong would have told of this socket.
    mutating func measured(_ trip: Duration) { shortest = trip }

    mutating func routeChanged() { (shortest, measures) = (nil, sent + 1) }

    /// The app went to the background. What the socket says there says nothing of the return, which asks again.
    mutating func wentAway() {
        (isAway, gone) = (true, nil)
        forget()
    }

    mutating func pause(_ now: Instant) { paused = paused ?? now }

    /// Reading goes on. Nothing if it never stopped.
    mutating func goOn(_ now: Instant) {
        guard let from = paused else { return }
        paused = nil
        if let open = question { question?.ends += now - max(from, open.began) }
        if !isAway { beginAnew(now) }
    }

    /// Reading goes on, or the app is back and nobody has asked for it: the time until now was no silence.
    mutating func beginAnew(_ now: Instant) {
        (isAway, quiet, deadline, measures) = (false, now, nil, sent + 1)
        guard question == nil, answered != nil else { return }
        answered = now
        forget()
    }

    // MARK: What follows

    /// What to do now. Asked again after each step but the last. `beside`: what a connection that all sockets share
    /// has brought so far.
    mutating func next(_ now: Instant, _ limits: Limits, beside heard: UInt64) -> Step {
        guard !isAway, gone != nil || !isPaused else { return .nothing }
        if heard != beside, limits.history != nil { quiet = now }
        beside = heard
        if gone == nil, question != nil, !isAsked, !isFull, textOut == nil || asking.isEmpty { return .ping }
        judge(now, limits)
        // What ends the socket, then what asks it.
        var ends = [gone].compactMap { $0 }, asks: [Instant] = []
        if gone == nil, question?.word != .due { ends = [deadline?.at, limits.history.map { quiet + $0 }].compactMap { $0 } }
        if ends.contains(where: { now >= $0 }) { return .drop }
        if gone == nil, limits.history == nil {
            if question != nil {
                // Its bytes come, and the pong is behind them.
                if let last = asking.last, last.messages != messages, !isFull { asks.append(last.left + Self.again) }
            } else if let answered {
                // Where no ping can leave, the text has the time of its own.
                if let asked = asking.first?.left ?? (isFull ? answered : nil) {
                    asks.append(asked + reply)
                    if now >= asked + reply {
                        ask(.silence, now)
                        return .fence
                    }
                }
                if !isFull, !isAsked || asking.isEmpty { asks.append(answered + reply) }
            }
        }
        if asks.contains(where: { now >= $0 }) { return .ping }
        return (ends + asks).min().map { .wait($0) } ?? .nothing
    }

    /// Sets the deadline of the first ping that is out, and a new one where the last has passed and something came.
    private mutating func judge(_ now: Instant, _ limits: Limits) {
        guard !asking.isEmpty || isFull && question != nil else { return deadline = nil }
        let word = question?.word ?? Word.none, end = question?.ends
        guard word != .due else { return }
        if let old = deadline, word == .none {
            let cameHere = messages != old.messages, came = cameHere || beside != old.beside
            guard now >= old.at, isTyped && cameHere || came && end.map({ now < $0 }) ?? true else { return }
        }
        var at = now + (isTyped ? limits.typed : limits.patience)
        // A return has a moment, as any time out of sight of a socket that nobody typed at. What is left of the time
        // after typed text stays.
        if isTyped ? word != .none : question?.reason == .wake {
            at = max(deadline?.at ?? now, now + (word == .given ? limits.grace : limits.wake))
        }
        if !isTyped { at = min(at, end ?? at) }
        deadline = (at, messages, beside)
        question?.word = .none
    }
}
