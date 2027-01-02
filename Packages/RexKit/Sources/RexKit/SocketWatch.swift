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
        /// The pane is back on show. What was asked or typed before gives its socket no time: silence soon says that it
        /// is dead.
        case wake
        /// The control connection's pong is late. Silence says the same, but not where something was typed.
        case late
        /// A WELCOME, or the end of a snapshot or a screen read. The socket has just worked.
        case stream
        /// A control connection that was lost and is back.
        case reconnect
        /// Typed text that nothing came after, or the return of a pane whose socket was silent.
        case silence

        var isUrgent: Bool { self == .wake || self == .late }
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
        var isTyped: Bool
        /// The control connection's word on the return is to come first.
        var wordIsDue: Bool
        /// How often it was asked again because the pong was old.
        var repeats = 0
    }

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
    /// When typed text was answered that nothing came after. Nil once the fence is up: the question has that then.
    private(set) var answered: Instant?
    private(set) var question: Question?
    /// The pings without a pong that ask about what is open now, oldest first, with the messages that had come.
    private var pings: [(number: Int, left: Instant, messages: UInt64)] = []
    /// The number of the last ping, and of the first one whose pong counts: what left before says nothing of a later
    /// question, or of text that was answered since.
    private var sent = 0, counts = 0
    /// Of the first one that measures this route: an older one may have gone another way, or waited until somebody read.
    private var measures = 0
    /// When the socket counts as dead, unless more came by then than this, here or on a connection that all sockets
    /// share; and since when it has that time.
    private var deadline: (from: Instant, at: Instant, messages: UInt64, beside: UInt64)?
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

    /// How long answered text, and then its ping, may go without an answer before the next step: a program answers
    /// a key within a round trip, or not at all.
    private var reply: Duration { max(.seconds(3), (shortest ?? .zero) * 6) }
    var isPaused: Bool { paused != nil }
    /// Nothing leaves while a pong could only come behind a message that nobody reads, nor in the background.
    var mayAsk: Bool { !isPaused && !isAway && gone == nil }
    /// Something is asked, or will be.
    var isOpen: Bool { question != nil || answered != nil || gone != nil }
    /// A ping may ask for a sign of life. Where another one is out, its pong is that.
    var mayShowLife: Bool { mayAsk && pings.isEmpty }
    var isTyped: Bool { question?.isTyped ?? (answered != nil) }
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
        let typed = reason != .wake && isTyped, old = reason == .wake ? nil : question
        // A socket that nobody typed at has the whole time of the new question.
        if !typed { deadline = nil }
        question = Question(reason: reason, began: old?.began ?? now, messages: old?.messages ?? messages,
                            ends: old?.ends ?? now + Self.life, isTyped: typed,
                            wordIsDue: wordIsDue || question?.wordIsDue == true)
        (answered, counts) = (nil, sent + 1)
        if reason == .wake { (isAway, quiet) = (false, now) }
    }

    /// The control connection has answered after the background: a return that waited for that is judged from now on.
    mutating func wordCame(_ now: Instant, _ limits: Limits) {
        guard let open = question, open.wordIsDue else { return }
        question?.wordIsDue = false
        quiet = now
        if open.reason == .wake { deadline = (now, now + limits.grace, open.messages, beside) }
    }

    mutating func textLeft() { textOut = messages }

    /// Said before the next one leaves. `isPiece`: the rest of the same long text follows, and its last answer is waited
    /// for.
    mutating func textEnded(delivered: Bool, isPiece: Bool = false, _ now: Instant) {
        if delivered, textOut == messages, !isPiece {
            // From here on the socket has the time of typed text, but at a return.
            if let open = question, open.reason != .wake, !open.isTyped {
                question?.isTyped = true
                deadline = nil
            }
            // Where a ping already asks about earlier text, this one waits for its own.
            if question == nil, answered == nil || isAsked { answered = now }
        }
        textOut = nil
        // What the text does to the screen comes behind its answer.
        counts = sent + 1
    }

    /// What was asked until now is no answer to anything from here on.
    private mutating func forget() { (pings, counts) = ([], sent + 1) }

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

    /// Its turn has come, a moment later. False if it may not leave any more: then it never was, and what it was for
    /// asks anew.
    mutating func leaves(_ number: Int) -> Bool {
        guard let i = pings.firstIndex(where: { $0.number == number }) else { return false }
        if !mayAsk {
            pings.remove(at: i)
            counts = sent + 1
        }
        return mayAsk
    }

    /// The pong of this ping is here. Returns what it answers: the fence may go down. `isWhole`: the stream runs,
    /// with no snapshot and no screen read under way.
    mutating func ponged(_ number: Int, _ now: Instant, isWhole: Bool) -> Reason? {
        guard gone == nil, let i = pings.firstIndex(where: { $0.number == number }) else { return nil }
        let ping = pings[i], took = now - ping.left, isBehindOutput = ping.messages != messages
        let isLate = took > (shortest.map { $0 + Self.late } ?? Self.lateFirst)
        pings.removeFirst(i + 1)
        (lastSign, quiet) = (now, now)
        deadline = nil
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
        guard pings.contains(where: { $0.number == number }) else { return false }
        gone = gone ?? end
        return true
    }

    /// The stream's own start took no longer than a ping would: what a first pong would have told of this socket.
    mutating func measured(_ trip: Duration) { shortest = trip }

    mutating func routeChanged() { (shortest, measures) = (nil, sent + 1) }

    /// The app went to the background. What was asked or typed until then is over for the socket: the return asks anew.
    mutating func wentAway() {
        (isAway, question, answered, deadline, gone) = (true, nil, nil, nil, nil)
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
        if answered != nil {
            answered = now
            forget()
        }
    }

    // MARK: What follows

    /// What to do now. Asked again after each step but the last. `beside`: what a connection that all sockets share
    /// has brought so far.
    mutating func next(_ now: Instant, _ limits: Limits, beside heard: UInt64) -> Step {
        guard !isAway else { return .nothing }
        if let gone { return now >= gone ? .drop : .wait(gone) }
        guard !isPaused else { return .nothing }
        if heard != beside, limits.history != nil { quiet = now }
        beside = heard
        if question != nil, !isAsked, textOut == nil || pings.isEmpty { return .ping }
        guard question?.wordIsDue != true else { return .nothing }
        judge(now, limits)
        var times = [deadline?.at, limits.history.map { quiet + $0 }].compactMap { $0 }
        if times.contains(where: { now >= $0 }) { return .drop }
        // A pong would come behind a snapshot.
        if let answered, limits.history == nil {
            let fence = pings.first.map { $0.left + reply }, own = isAsked ? nil : answered + reply
            if let fence, now >= fence {
                ask(.silence, now)
                return .fence
            }
            if let own, now >= own { return .ping }
            times += [fence, own].compactMap { $0 }
        }
        return times.min().map { .wait($0) } ?? .nothing
    }

    /// Sets the deadline of the first ping that is out, and a new one where the last has passed and something came.
    private mutating func judge(_ now: Instant, _ limits: Limits) {
        guard !pings.isEmpty else { return deadline = nil }
        var seen = messages
        if let old = deadline {
            // Panes that began to load meanwhile share the link with what is on its way.
            let at = isTyped ? max(old.at, old.from + limits.typed) : old.at
            deadline?.at = at
            let cameHere = messages != old.messages, came = cameHere || beside != old.beside
            guard now >= at, isTyped && cameHere || came && question.map({ now < $0.ends }) ?? true else { return }
        } else if let open = question, open.reason == .wake {
            seen = open.messages
        }
        var at = now + (isTyped ? limits.typed : question?.reason.isUrgent == true ? limits.wake : limits.patience)
        if let open = question, !isTyped { at = min(at, open.ends) }
        deadline = (now, at, seen, beside)
    }
}
