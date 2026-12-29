import Foundation
import GlanceModel
import UserNotifications

/// Enter and Interrupt on a question's notification: the names iOS knows them by, and how the
/// payload of the push becomes the wait an action answers (docs/notifications.md, Answering
/// from a notification). Pure.
enum PushAction {
    /// The category of a question whose push names its wait (`record`, `fp`). Only this one
    /// has the actions: a push from a Beacon that names no wait is `plain` and shows none.
    static let category = "AGENT_BLOCKED_ACT"
    /// A question without actions: from an earlier Beacon, or one whose action typed nothing.
    static let plain = "AGENT_BLOCKED"

    /// A finished agent whose push names its report: Reply. Without the report it is
    /// `finishedPlain`, as from an earlier Beacon, and has no action.
    static let finished = "AGENT_DONE_ACT"
    static let finishedPlain = "AGENT_DONE"
    /// The identifier of Reply.
    static let reply = "REPLY"
    /// The app's own: a reply that wasn't sent and is a draft in its pane.
    static let replyKept = "AGENT_REPLY_KEPT"
    /// Names the notification about one reply, and through it that reply's draft.
    static func replyIdentifier(_ id: UUID) -> String { "reply-\(id.uuidString)" }
    static func replyID(_ identifier: String) -> UUID? {
        identifier.hasPrefix("reply-") ? UUID(uuidString: String(identifier.dropFirst("reply-".count))) : nil
    }
    /// Names the word that an action (`actionID`) wasn't sent. Not the push's identifier, which the agent's next
    /// question has too: neither takes the other's place.
    static func unsentIdentifier(_ action: String) -> String { "unsent-\(action)" }
    /// A notice that is its own and only copy.
    static let notice = "NOTICE"

    /// An agent's request that its notification shows whole: Deny and Allow Once.
    static let choice = "AGENT_CHOICE"
    /// Any other open request: a tap opens its sheet.
    static let pick = "AGENT_PICK"
    /// The question of one of Rex's own actions: a tap opens its pane.
    static let question = "QUESTION"
    static let deny = "DENY"
    static let allowOnce = "ALLOW_ONCE"

    /// The first button of every category that has any. It does what a tap on the notification does.
    static let show = "SHOW"
    /// Whether this opens what the notification is about, and sends nothing.
    static func opens(_ identifier: String) -> Bool { identifier == show || identifier == UNNotificationDefaultActionIdentifier }

    /// What a button of `choice` decides. Never anything that lasts.
    static func role(_ identifier: String) -> AgentChoice.Decision.Role? {
        switch identifier {
        case deny: .deny
        case allowOnce: .allow
        default: nil
        }
    }

    /// The very request a notification is about, and the one computer it came from. It is never looked for
    /// by its pane, which is only asked whether it still waits.
    static func ask(_ info: [String: String], servers: [Server]) -> Ask? {
        guard let id = info["ask"], AgentChoice.isID(id), let address = info["server"], let from = server(address, among: servers) else { return nil }
        return Ask(id: id, computer: from.id, session: info["session_id"] ?? "", block: info["block_id"] ?? "")
    }

    struct Ask: Equatable, Sendable {
        var id: String
        var computer: String
        var session: String
        var block: String
    }

    /// The one server with this address. Nil when it fits none, or more than one.
    private static func server(_ address: String, among servers: [Server]) -> Server? {
        let route = PushRoute(server: address, sessionID: "")
        let from = servers.filter { route.matches(id: $0.id, serverURL: $0.url, hostName: $0.hostName) }
        return from.count == 1 ? from[0] : nil
    }

    /// What becomes of the notification after Deny or Allow Once, and whether a tap on it opens the request's
    /// sheet, which shows Beacon's own text: unless an answer may have arrived, or only the pane can take one.
    static func outcome(_ end: ChoiceEnd) -> (Outcome, isOpen: Bool) {
        switch end {
        case .sent: (.remove, false)
        // From here on a tap opens the pane.
        case .answered: (.replace(ChoiceCopy.answered), false)
        case .ended: (.replace(ChoiceCopy.ended), false)
        case .waits: (.replace(ChoiceCopy.onlyInPane), false)
        case .unsure: (.replace(ChoiceCopy.unsure), false)
        // And here the sheet.
        case .unreached: (.replace(NotificationCopy.choiceUnreached), true)
        case .onlyInPane: (.replace(NotificationCopy.choiceNotSent), true)
        case .notAllowed: (.replace(NotificationCopy.actionLocked), true)
        }
    }

    static func identifier(_ kind: WatchAction.Kind) -> String {
        switch kind {
        case .enter: "ENTER"
        case .interrupt: "INTERRUPT"
        }
    }

    /// Nil for anything that is no action of ours: the tap on the notification itself, its
    /// dismissal, an action of a later version.
    static func kind(_ identifier: String) -> WatchAction.Kind? {
        WatchAction.Kind.allCases.first { self.identifier($0) == identifier }
    }

    /// One of the app's servers, as far as a push is matched against it.
    struct Server: Equatable, Sendable {
        /// `ServerConnection.id`, as `WatchAction.Target.server` holds it.
        var id: String
        var url: String
        var hostName: String?
    }

    /// The wait a push names, on the server it came from. Nil when the payload names no wait
    /// (no session, pane or fingerprint, or neither a record nor a report), when its server is not one of the app's,
    /// and when its address fits more than one of them: an action never guesses where to type.
    /// `at`, the report the push is about, is optional: a Beacon before 0.10.0 sends none. A
    /// push without `record` is about the pane's root record, whose id is empty, and only its
    /// report names that one.
    static func target(_ info: [String: String], servers: [Server]) -> WatchAction.Target? {
        func text(_ key: String) -> String? { info[key].flatMap { $0.isEmpty ? nil : $0 } }
        guard let address = text("server"), let session = text("session_id"), let block = text("block_id"),
              let fp = text("fp") else { return nil }
        let record = text("record") ?? "", at = text("at")
        guard WatchAction.Target.isNamed(record: record, at: at) else { return nil }
        guard let from = server(address, among: servers) else { return nil }
        return WatchAction.Target(server: from.id, session: session, block: block, record: record, fp: fp, at: at)
    }

    /// Names one tap on one delivered notification, so a tap that reaches the app twice types
    /// once (`GlanceActions` answers a known id from memory). The request's identifier alone
    /// would not do: it is the push's collapse id, which a pane's next question from the same
    /// status record has again, and that question's tap must be typed. The time the
    /// notification was delivered tells the two apart.
    static func actionID(request: String, delivered: Date, kind: WatchAction.Kind) -> String {
        actionID(request: request, delivered: delivered, action: kind.rawValue)
    }

    static func actionID(request: String, delivered: Date, action: String) -> String {
        "\(request)|\(Int64((delivered.timeIntervalSince1970 * 1000).rounded()))|\(action)"
    }

    /// The payload's own fields: every string at its top level. `aps` is the system's part
    /// and is left out.
    static func fields(_ userInfo: [AnyHashable: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in userInfo {
            if let key = key as? String, let value = value as? String { out[key] = value }
        }
        return out
    }

    /// What becomes of the notification once the action has ended.
    enum Outcome: Equatable, Sendable {
        /// Typed: the notification is done with.
        case remove
        /// Not typed: the notification comes back, saying this.
        case replace(String)
        /// The same tap again: the first one decides what the notification becomes.
        case leave
    }

    /// Nil: no answer at all (no app model in time, a payload that names no wait, a server
    /// that is not the app's or not one alone, the system's time ran out).
    static func outcome(_ answer: GlanceActions.Answer?) -> Outcome {
        switch answer {
        case .repeated: .leave
        // The wait was answered a moment ago, from the watch or another notification, so
        // nothing was typed. It is never removed for that: an agent can ask the very same
        // question again within the hold, and that alert must not be lost.
        case .answered: .replace(NotificationCopy.actionAnswered)
        case .fresh(.sent): .remove
        case .fresh(.changed): .replace(NotificationCopy.actionChanged)
        // Not confirmed: it may have been typed, and only the pane can say.
        case .fresh(.unreachable), .fresh(.unconfirmed), nil: .replace(NotificationCopy.actionFailed)
        }
    }
}

/// What iOS hands over when a notification's action is tapped, as far as the app reads it.
struct PushActionResponse: Equatable, Sendable {
    /// The action's identifier.
    var action: String
    /// The notification's request identifier, which removes it.
    var request: String
    /// When the notification was delivered.
    var delivered: Date
    var title: String
    var subtitle: String
    /// What the notification showed. Read only to compare it with Beacon's own text (`ChoiceNotice`).
    var body: String
    var thread: String
    /// `PushAction.fields` of the payload.
    var info: [String: String]
    /// What was typed or dictated, for Reply.
    var text: String?

    init(action: String, request: String, delivered: Date, title: String = "", subtitle: String = "", body: String = "", thread: String = "",
         info: [String: String], text: String? = nil) {
        self.body = body
        self.text = text
        self.action = action
        self.request = request
        self.delivered = delivered
        self.title = title
        self.subtitle = subtitle
        self.thread = thread
        self.info = info
    }

    init(_ response: UNNotificationResponse) {
        let request = response.notification.request
        self.init(action: response.actionIdentifier, request: request.identifier, delivered: response.notification.date,
                  title: request.content.title, subtitle: request.content.subtitle, body: request.content.body, thread: request.content.threadIdentifier,
                  info: PushAction.fields(request.content.userInfo), text: (response as? UNTextInputNotificationResponse)?.userText)
    }
}

/// Answers what is tapped on an agent's notification: Reply on a finished one (`reply`), and Enter
/// or Interrupt on a question's. It builds the same
/// `WatchAction` the watch sends and hands it to `GlanceActions`, so the same guard decides:
/// the status is read, and one write goes out only while the pane still shows that wait.
///
/// - Typed: the delivered notification is removed, if it is still the one that was tapped.
/// - Not typed, for any reason, one of them that another action answered the same wait a
///   moment ago: the notification is put back under an identifier of its own, so it is never
///   lost and takes no newer one's place: as a banner, since the person who just tapped takes it for sent otherwise, without a
///   sound and without actions, with the payload's fields, so a tap opens the pane. Its text says why.
/// - The same tap delivered again: nothing, the first one decides.
///
/// It asks, plays and shows nothing else. Every wait has a limit: the app's model after a
/// launch in the background (`modelLimit`), the action itself (`GlanceActions`), and the
/// write to Notification Center (`centerLimit`). When the system's time for the background
/// runs out first, the action ends inside that moment: the notification is put back and iOS
/// is told before the background task ends, and nothing is typed from then on.
@MainActor
final class NotificationActions {
    /// What it needs of Notification Center, so tests can stand in for it.
    @MainActor
    struct Center {
        var remove: @MainActor ([String]) -> Void
        /// What is in the list now.
        var delivered: @MainActor () async -> [Delivered]
        /// Puts the notification back, and returns once Notification Center has it.
        var replace: @MainActor (Replacement) async -> Void
        /// The same, handed over and not waited for: for the moment the system's time ends.
        var post: @MainActor (Replacement) -> Void
        /// Puts one in the list after so many seconds, unless it is removed or replaced first.
        /// Returns once that is certain, false when Notification Center doesn't take it.
        var schedule: @MainActor (Replacement, TimeInterval) async -> Bool

        static let live = Center(
            remove: {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0)
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
            },
            delivered: {
                await withCheckedContinuation { (c: CheckedContinuation<[Delivered], Never>) in
                    UNUserNotificationCenter.current().getDeliveredNotifications { list in
                        c.resume(returning: list.map { Delivered(identifier: $0.request.identifier, at: $0.date) })
                    }
                }
            },
            replace: { replacement in
                let request = UNNotificationRequest(identifier: replacement.identifier, content: replacement.content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(request)
            },
            post: { replacement in
                let request = UNNotificationRequest(identifier: replacement.identifier, content: replacement.content, trigger: nil)
                UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
            },
            schedule: { replacement, seconds in
                let later = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
                let request = UNNotificationRequest(identifier: replacement.identifier, content: replacement.content, trigger: later)
                do { try await UNUserNotificationCenter.current().add(request) } catch { return false }
                return true
            })
    }

    /// A notification in the list. Its identifier may be a later push's too, and the time tells them apart.
    struct Delivered: Equatable, Sendable {
        var identifier: String
        var at: Date
    }

    /// The notification that takes the place of one whose action typed nothing.
    struct Replacement: Equatable, Sendable {
        var identifier: String
        var title: String
        var subtitle: String
        var body: String
        var thread: String
        var info: [String: String]
        var category = PushAction.plain

        /// A banner without a sound, which a Focus holds back, and without actions: it only says what
        /// happened and opens the pane.
        var content: UNNotificationContent {
            let c = UNMutableNotificationContent()
            c.title = title
            c.subtitle = subtitle
            c.body = body
            c.threadIdentifier = thread
            c.categoryIdentifier = category
            c.userInfo = info
            c.interruptionLevel = .active
            c.sound = nil
            return c
        }
    }

    /// What it needs of the app: its servers, and the one place that types for an action.
    /// `handle`'s second argument is asked right before the write: false types nothing.
    @MainActor
    struct Model {
        var servers: @MainActor () -> [PushAction.Server]
        var handle: @MainActor (WatchAction, @escaping @MainActor () -> Bool) async -> GlanceActions.Answer
        /// Sends a reply (`ReplySender.send`): its text, the tap it came from, and the result it answers.
        var reply: @MainActor (_ text: String, _ tap: String, WatchAction.Target, ReplySender.Progress,
                               @escaping @MainActor () -> Bool) async -> ReplySender.Outcome
        /// Answers an agent's request (`AppModel.answerChoice`): which one, what to decide, and the
        /// notification's own body.
        var choose: @MainActor (PushAction.Ask, AgentChoice.Decision.Role, _ shown: String,
                                _ mayLeave: @escaping @MainActor () -> Bool) async -> ChoiceEnd = { _, _, _, _ in .unreached }
        /// Whether this iPhone shows a request's notification whole now (`NotificationRoom.showsWhole`).
        var showsWhole: @MainActor () -> Bool = { false }
    }

    /// One action's end: what became of the notification is decided once, and iOS is told once.
    @MainActor
    private final class Job {
        private var settled = false
        private var handled: (@MainActor () -> Void)?

        init(_ handled: @escaping @MainActor () -> Void) {
            self.handled = handled
        }

        /// True for the one caller that may decide what the notification becomes.
        func settle() -> Bool {
            guard !settled else { return false }
            settled = true
            return true
        }

        func tell() {
            let h = handled
            handled = nil
            h?()
        }
    }

    /// The system's time for one action: whether it ran out, and what waits to hear of it.
    @MainActor
    private final class Expiry {
        private(set) var expired = false
        private var heard: (@MainActor () -> Void)?

        func expire() {
            expired = true
            let h = heard
            heard = nil
            h?()
        }

        /// `hear` runs once, when the time runs out, or now if it has.
        func onExpire(_ hear: @escaping @MainActor () -> Void) {
            if expired { hear() } else { heard = hear }
        }
    }

    struct Parts {
        var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max($0, 0) * 1_000_000_000)) }
        /// The longest to wait for the app's model, after the system launched the app in the
        /// background for the action.
        var modelLimit: TimeInterval = 5
        /// The longest to wait for Notification Center to take the replacement.
        var centerLimit: TimeInterval = 2
        /// When the word about a reply shows by itself, should iOS end the app before it is known:
        /// after all the time the system gives.
        var replyWord: TimeInterval = 60
        /// The longest Deny or Allow Once may take, inside the system's time for the background.
        var choiceLimit: TimeInterval = 25
    }

    private let center: Center
    private let parts: Parts
    /// Require Face ID is on: what takes a notification's place names nothing either.
    private let hidesText: @MainActor () -> Bool
    /// Takes the system's time for a job in the background, and gives back how to end it.
    /// Its argument runs if that time runs out first.
    private let background: @MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void
    private var model: Model?
    private var waiting: [CheckedContinuation<Model?, Never>] = []
    /// The replies taken since the launch, by their notification's identifier.
    private var replies: Set<String> = []
    /// The same for Deny and Allow Once, by tap.
    private var choices: Set<String> = []

    init(center: Center = .live, parts: Parts = Parts(), hidesText: @escaping @MainActor () -> Bool = { Prefs.shared.requireFaceID },
         background: @escaping @MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void = { expired in
             let task = BackgroundTask(name: "notification_action", expired: expired)
             return { task.end() }
         }) {
        self.center = center
        self.parts = parts
        self.hidesText = hidesText
        self.background = background
    }

    /// Whether the app's model is there.
    var isAttached: Bool { model != nil }

    /// The app's model is there. Actions that waited for it go on.
    func attach(_ model: Model) {
        self.model = model
        let waiting = waiting
        self.waiting = []
        for w in waiting { w.resume(returning: model) }
    }

    /// One tapped action, from the tap to what the notification becomes. `handled` tells iOS
    /// the response was handled: it is called once, when all of it has ended, or in the
    /// moment the system's time for the background runs out, whichever is first.
    func handle(_ response: PushActionResponse, handled: @escaping @MainActor () -> Void = {}) async {
        if response.action == PushAction.reply { return await reply(response, handled: handled) }
        if let role = PushAction.role(response.action) { return await choose(role, response, handled: handled) }
        guard let kind = PushAction.kind(response.action) else { return handled() }
        func replacement(_ words: String) -> Replacement { word(words, on: response, as: Self.unsent(response)) }
        let job = Job(handled)
        let expiry = Expiry()
        // The app may be in the background, or launched there for this. When that time runs
        // out the task ends as soon as this closure returns, so everything left is done in
        // it: the notification is put back, not waited for, and iOS is told.
        let end = background { [center] in
            if job.settle() { center.post(replacement(NotificationCopy.actionFailed)) }
            job.tell()
            expiry.expire()
        }
        defer {
            end()
            job.tell()
        }
        let answer = await run(until: expiry) { [weak self] in await self?.answer(kind, response, expiry) }
        guard job.settle() else { return }
        switch PushAction.outcome(answer) {
        case .leave:
            break
        case .remove:
            await removeAnswered(response)
        case .replace(let words):
            await put(replacement(words))
        }
    }

    /// What is said of an action on `response`. While Require Face ID is on it names nothing and quotes
    /// nothing, a reply's text neither, and still opens the pane.
    private func word(_ words: String, on response: PushActionResponse, as identifier: String, category: String = PushAction.plain) -> Replacement {
        guard !hidesText() else {
            return Replacement(identifier: identifier, title: Brand.appName, subtitle: "", body: NotificationCopy.actionLocked,
                               thread: response.thread,
                               info: response.info.filter { ["server", "session_id", "window_id", "block_id", "ask", "opens"].contains($0.key) }, category: category)
        }
        return Replacement(identifier: identifier, title: response.title, subtitle: response.subtitle,
                           body: words, thread: response.thread, info: response.info, category: category)
    }

    private static func unsent(_ response: PushActionResponse) -> String {
        PushAction.unsentIdentifier(PushAction.actionID(request: response.request, delivered: response.delivered, action: response.action))
    }

    /// Removes the notification that was answered, but not a newer one that has its identifier by now: that is
    /// the agent's next question.
    private func removeAnswered(_ response: PushActionResponse) async {
        let delivered = center.delivered
        let there = await within(parts.centerLimit) { await delivered() } ?? []
        // Compared as `actionID` does, to the millisecond.
        func name(_ request: String, _ at: Date) -> String { PushAction.actionID(request: request, delivered: at, action: response.action) }
        if there.contains(where: { name($0.identifier, $0.at) == name(response.request, response.delivered) }) { center.remove([response.request]) }
    }

    /// Puts a notification into the list, and waits for that, `centerLimit` at most.
    private func put(_ replacement: Replacement) async {
        let replace = center.replace
        _ = await within(parts.centerLimit) {
            await replace(replacement)
            return true
        }
    }

    /// Deny or Allow Once, from the tap to what the notification becomes, with the limits of the other
    /// actions. An answer that may have left is told as such, also when the time runs out. Allow Once is refused
    /// when the notification may not have been whole, before anything is asked and again as the last thing
    /// before the answer leaves.
    private func choose(_ role: AgentChoice.Decision.Role, _ response: PushActionResponse, handled: @escaping @MainActor () -> Void) async {
        let job = Job(handled)
        let expiry = Expiry()
        var left = false, over = false, cut = false
        func told(_ end: ChoiceEnd?) -> Replacement? {
            let (outcome, isOpen) = PushAction.outcome(cut ? .onlyInPane : end ?? (left ? .unsure : .unreached))
            guard case .replace(let words) = outcome else { return nil }
            var word = word(words, on: response, as: Self.unsent(response))
            if !isOpen { word.info["ask"] = nil }
            return word
        }
        let end = background { [center] in
            if job.settle(), let word = told(nil) { center.post(word) }
            job.tell()
            expiry.expire()
        }
        defer {
            end()
            job.tell()
        }
        // The same tap again: the first one decides.
        guard choices.insert(PushAction.actionID(request: response.request, delivered: response.delivered, action: response.action)).inserted else {
            _ = job.settle()
            return
        }
        let answer = await run(until: expiry) { [weak self] () -> ChoiceEnd? in
            guard let self else { return nil }
            return await self.within(self.parts.choiceLimit) {
                guard let model = await self.attached(), let ask = PushAction.ask(response.info, servers: model.servers()) else { return nil }
                if role != .deny {
                    let fits = NotificationRoom.holds(title: response.title, subtitle: response.subtitle, body: response.body)
                    guard fits, model.showsWhole() else {
                        cut = true
                        return nil
                    }
                }
                return await model.choose(ask, role, response.body) { [hidesText = self.hidesText] in
                    // Turned on since the notification came, Require Face ID holds for it too.
                    guard !expiry.expired, !over, !hidesText() else { return false }
                    guard role == .deny || model.showsWhole() else {
                        cut = true
                        return false
                    }
                    left = true
                    return true
                }
            }
        }
        over = true
        guard job.settle() else { return }
        if let word = told(answer) { await put(word) } else { await removeAnswered(response) }
    }

    /// Reply, from its text to what the person is told: nothing when it was sent, else one quiet
    /// notification that says where the text is. It has the limits of the other actions. Before
    /// anything else a notification with the text is due, which shows only if iOS ends the app
    /// before the end of this is known. Without it nothing is typed.
    private func reply(_ response: PushActionResponse, handled: @escaping @MainActor () -> Void) async {
        let text = ReplyText.clean(response.text ?? "")
        let tap = PushAction.actionID(request: response.request, delivered: response.delivered, action: PushAction.reply)
        // A notification of its own: under the push's identifier the agent's next result would take
        // its place.
        let identifier = PushAction.replyIdentifier(ReplySender.id(tap: tap, text: text))
        func word(_ words: String, category: String = PushAction.notice) -> Replacement {
            self.word(words, on: response, as: identifier, category: category)
        }
        func told(_ outcome: ReplySender.Outcome) -> Replacement? {
            switch outcome {
            case .sent, .again: nil
            case .kept(let why): word(NotificationCopy.replyKept(why, text: text), category: why == .gone ? PushAction.notice : PushAction.replyKept)
            case .lost: word(NotificationCopy.replyLost(text))
            case .typed: word(NotificationCopy.replyTyped(text))
            case .unknown: word(NotificationCopy.replyUnknown(text))
            }
        }
        let job = Job(handled)
        let expiry = Expiry()
        let progress = ReplySender.Progress()
        let end = background { [center] in
            if job.settle(), !text.isEmpty, let told = told(progress.tell()) { center.post(told) }
            job.tell()
            expiry.expire()
        }
        defer {
            end()
            job.tell()
        }
        guard !text.isEmpty else {
            if job.settle() { await put(word(NotificationCopy.replyEmpty)) }
            return
        }
        // The same tap again: the first one decides, and what is due belongs to it.
        guard replies.insert(identifier).inserted else {
            _ = job.settle()
            return
        }
        let schedule = center.schedule, after = parts.replyWord
        let due = await within(parts.centerLimit) { await schedule(word(NotificationCopy.replyCutOff(text)), after) } ?? false
        let answer = await run(until: expiry) { [weak self] () -> ReplySender.Outcome? in
            guard let self, let model = await self.attached(), !expiry.expired,
                  let target = PushAction.target(response.info, servers: model.servers()) else { return nil }
            return await model.reply(text, tap, target, progress) { due && !expiry.expired }
        }
        guard job.settle() else { return }
        let outcome = answer ?? .lost
        // Only what is this reply's own. iOS has cleared the notification that was answered, and its
        // identifier is the pane's and record's: by now it may name the agent's next question.
        if outcome == .sent || outcome == .again { center.remove([identifier]) }
        if let told = told(outcome) { await put(told) }
    }

    /// The action's answer, or nil when there is none or the system's time ran out first.
    /// A run the time ran out on goes on to its own limits by itself and types nothing: the
    /// write asks `expiry` first.
    private func run<T: Sendable>(until expiry: Expiry, _ work: @escaping @MainActor () async -> T?) async -> T? {
        let race = Race()
        return await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
            expiry.onExpire {
                guard !race.over else { return }
                race.over = true
                done.resume(returning: nil)
            }
            Task { @MainActor in
                let result = await work()
                guard !race.over else { return }
                race.over = true
                done.resume(returning: result)
            }
        }
    }

    private func answer(_ kind: WatchAction.Kind, _ response: PushActionResponse, _ expiry: Expiry) async -> GlanceActions.Answer? {
        guard let model = await attached() else { return nil }
        guard let target = PushAction.target(response.info, servers: model.servers()) else { return nil }
        let id = PushAction.actionID(request: response.request, delivered: response.delivered, kind: kind)
        return await model.handle(WatchAction(id: id, kind: kind, target: target)) { !expiry.expired }
    }

    /// The app's model, waited for `modelLimit` at most. Nil when it never came.
    private func attached() async -> Model? {
        if let model { return model }
        return await within(parts.modelLimit) { [weak self] in
            await withCheckedContinuation { (c: CheckedContinuation<Model?, Never>) in
                guard let self else { return c.resume(returning: nil) }
                if let model = self.model { return c.resume(returning: model) }
                self.waiting.append(c)
            }
        }
    }

    /// Which of the work and the limit ended first. Used on the main actor only.
    @MainActor
    private final class Race {
        var over = false
    }

    /// `work`'s value, or nil when it took longer than `limit`. `work` goes on by itself then;
    /// what it gives is dropped.
    private func within<T>(_ limit: TimeInterval, _ work: @escaping @MainActor () async -> T?) async -> T? {
        let race = Race()
        let sleep = parts.sleep
        return await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
            Task { @MainActor in
                let value = await work()
                guard !race.over else { return }
                race.over = true
                done.resume(returning: value)
            }
            Task { @MainActor in
                await sleep(limit)
                guard !race.over else { return }
                race.over = true
                done.resume(returning: nil)
            }
        }
    }
}
