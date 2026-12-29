import Foundation
import GlanceModel
import RexKit

/// The messages the app says in more than one place, each worded once. A computer is named by
/// its name, never as "the server" or "the Mac"; a server's own error text, an error's
/// `localizedDescription` and an action's id never reach the user (`reason(_:computer:)`).
enum Messages {
    // MARK: Reaching a computer

    /// The computer doesn't answer: asleep, or Rex isn't running.
    static func asleep(_ name: String) -> String {
        "\(capitalized(name)) isn't answering. It may be asleep, or Rex isn't running there. Wake it or open Rex, then try again."
    }
    static let asleepShort = "Not answering"

    /// This iPhone's network can't reach the computer.
    static func outOfRange(_ name: String) -> String {
        "Can't reach \(name) from this network. Connect this \(DeviceWord.current) to the same network or VPN as \(name), then try again."
    }
    static let outOfRangeShort = "Out of range"

    /// This iPhone is on a tailnet, but not the one the computer's Tailscale name is on.
    static func otherTailscaleAccount(_ name: String) -> String {
        "Tailscale on this \(DeviceWord.current) is signed in to a different account than \(name)."
    }
    static let otherTailscaleAccountFix = "Sign in with the account you used in Rex."

    /// Known before anything was tried: the computer is offline.
    static func offline(_ name: String) -> String { "\(capitalized(name)) is offline. Try again when it's back." }

    // MARK: Sending

    /// It never left this iPhone: the connection dropped first.
    static func notSent(_ name: String) -> String { "Not sent: the connection to \(name) dropped. Try again when it's back." }

    /// It left, and the connection dropped before the answer: it may have run.
    static let sentUnknown = "The connection dropped while sending. Check the pane before trying again."

    /// Compose's line over a message, or a reply from a notification, of which nobody knows whether it arrived.
    static let maybeInPane = "This may already be in the pane. Check before sending."

    /// A long message's first part arrived and the rest was dropped or refused, its Return with it.
    static let sentPartly = "Only part of the message was sent. Check the pane before trying again."

    /// The same of a message that is in Compose again.
    static let messageUnknown = "The connection dropped while sending. Your message is still in Compose. Check the pane before sending it again."
    static let messagePartly = "Only part of the message was sent. All of it is still in Compose. Check the pane before sending it again."

    /// The phone's storage is full: what isn't saved first isn't sent.
    static let messageNotSaved = "Not sent: the message couldn't be saved on this \(DeviceWord.current). Free up some space and try again."

    /// The pane was still reconnecting, so nothing was sent.
    static let stillReconnecting = "Not sent: the pane was still reconnecting. Try again in a moment."

    /// A paste that was asked about didn't go, for no reason that is known here.
    static let nothingSent = "Nothing was sent. Try again."

    /// It would have been typed before a message of Compose that is on its way.
    static let messageGoesFirst = "Not sent: a message was on its way to this pane. Try again."

    /// An action wanted to type while a message for the same pane was being saved.
    static let actionBeforeMessage = "The action didn't type anything: a message was on its way to this pane. Run it again."

    /// The screen changed under input that was held, so nothing was sent.
    static let paneChanged = "The pane changed. Nothing was sent."

    /// Compose holds text for an agent that isn't in front in the pane now, or that can't be told.
    static let agentGone = "Not sent: the agent this message is for isn't running here now."
    /// Another program came to the front in the pane before the message, or the file, left.
    static let otherProgram = "Another program is in front now, so nothing was sent. Check the pane, then send again."
    /// A file whose path the computer would type into a program that runs somewhere else.
    static func cantInsert(into program: String) -> String { "Can't insert a file while \(program) is in front. Nothing was sent." }

    /// A close of the tab whose saved text shows: nobody sees what runs in it now.
    static let notClosed = "Not closed: the tab is still loading. Try again in a moment."

    /// The pane on screen closed.
    static let thisPaneClosed = "This pane closed."
    /// A pane that isn't on screen, or that the user acted on a moment ago, closed.
    static let paneClosed = "That pane closed."
    /// The system made no window for New Window.
    static let noNewWindow = "A new window can't open here."

    /// Jump to Waiting or Next Agent with nowhere to go.
    static let noNextAgent = "No agent is waiting, and nothing new has finished."

    /// Replies from notifications whose pane is gone.
    static func replyPaneClosed(_ count: Int, unsure: Bool) -> String {
        let what = count == 1 ? "Your reply" : "Your replies"
        return "\(what) \(unsure ? "may not have been" : count == 1 ? "wasn't" : "weren't") sent. \(count == 1 ? "Its pane is" : "Their panes are") closed."
    }
    /// Text meant for one agent, and Compose holds a message for another in that pane.
    static let composeForAnother = "Compose holds a message for another agent. Send it or clear it first."
    /// Enter or Interrupt from an agent's row: the row's report is no longer the pane's.
    static let agentMovedOn = "Not sent. The agent has moved on."
    /// The same, right after another one for the same wait or turn.
    static let keyJustSent = "Not sent again. This agent got a key a moment ago."
    static func notReached(_ name: String) -> String { "Not sent. Can't reach \(name)." }
    /// It left and no answer came.
    static let unconfirmed = "Couldn't confirm. Check the pane."

    // MARK: Keep Awake

    static func keepAwakeOn(_ name: String) -> String {
        "\(capitalized(name)) stays awake while an agent works and it is plugged in. Closing a laptop's lid still puts it to sleep."
    }
    /// How the switch was turned: what to say, if anything.
    static func keepAwake(_ change: ComputerReadings.Change, on: Bool, computer name: String) -> String? {
        switch change {
        case .done: on ? keepAwakeOn(name) : nil
        case .failed: "Couldn't change Keep Awake on \(name). Try again."
        case .unavailable: "Keep Awake isn't available on \(name) now."
        case .unknown: "Couldn't confirm the change on \(name). Check Keep Awake there again."
        }
    }

    // MARK: Files

    /// The camera's photo couldn't be read or put aside for sending.
    static let photoLost = "Couldn't keep the photo. Take it again."
    /// The file Send Diagnostics shares couldn't be written: this device is out of room.
    static let diagnosticsNotWritten = "Couldn't write the diagnostics file. Free up some space on this \(DeviceWord.current), then try again."
    /// The drafts in Compose couldn't be written: this device is out of room.
    static let draftsNotSaved = "Couldn't save your drafts. Free up some space on this \(DeviceWord.current)."
    /// The same for the list of messages sent before.
    static let messagesNotSaved = "Couldn't save your recent messages. Free up some space on this \(DeviceWord.current)."
    static let downloadFailed = "Couldn't download that file. Try again."

    /// Mark Up Page: the page loaded, or went on to another address, as its picture was taken.
    static let pageChanged = "The page changed. Try again."
    /// The agent picked for a marked page can't take it: the list is there to pick another.
    static let agentNotRunning = "That agent isn't running any more. Choose another."
    static let agentPaneClosed = "That pane closed. Choose another."

    // MARK: Rex

    /// Rex on the computer lacks what this needs.
    static func rexTooOld(_ name: String) -> String { "Rex on \(name) is too old for this. Update Rex there." }
    /// The same, saying what it was for: "send files", "open files", "browse folders".
    static func updateRex(_ name: String, to what: String) -> String { "Update Rex on \(name) to \(what)." }

    /// The computer answered with an error.
    static func refused(_ name: String) -> String { "\(capitalized(name)) refused it." }
    /// The answer to a close question that is no longer true (`CloseQuestion`): "The tab changed."
    /// `begun`: some had closed by then.
    static func closeChanged(_ noun: String, begun: Bool = false) -> String {
        "The \(noun) changed. \(begun ? "The rest were left open." : "Nothing was closed.")"
    }
    /// The same before the computer was read on this connection: "close the tab".
    static func closeUnread(_ what: String, computer name: String) -> String {
        "Couldn't \(what). \(capitalized(name)) is still reconnecting. Try again in a moment."
    }
    /// What it acted on is no longer there.
    static let gone = "It's gone."

    // MARK: Lists

    /// Nothing paired yet, wherever a list of computers would be.
    static let noComputers = "No computers yet. Pair one in Settings."

    /// "1 computer", "3 computers".
    static func computers(_ n: Int) -> String { n == 1 ? "1 computer" : "\(n) computers" }

    // MARK: Errors

    /// Why a call to `name` failed, in words: by what happened, never by the error's own text.
    /// - Never sent: the connection dropped first.
    /// - Sent and the connection broke, or any error that isn't the server's: the connection dropped.
    /// - The thing is gone, Rex there is too old, or the server refused it.
    static func reason(_ error: Error, computer name: String) -> String {
        switch Failure(error) {
        case .notSent: notSent(name)
        case .dropped: "The connection to \(name) dropped."
        case .gone: gone
        case .tooOld: rexTooOld(name)
        case .refused: refused(name)
        }
    }

    /// "Couldn't close the tab. Desk refused it."
    static func couldNot(_ what: String, _ error: Error, computer name: String) -> String {
        "Couldn't \(what). \(reason(error, computer: name))"
    }

    /// What kind of failure an error is, read from its code alone.
    enum Failure: Equatable {
        case notSent, dropped, gone, tooOld, refused

        init(_ error: Error) {
            guard let e = error as? RexError else {
                self = .dropped
                return
            }
            if e.neverSent { self = .notSent; return }
            switch e.code {
            case "client": self = .dropped
            case "not_found", "session_not_found", "block_not_found", "window_not_found": self = .gone
            case "revision_too_low", "method_not_found", "not_supported": self = .tooOld
            default: self = .refused
            }
        }
    }

    // MARK: A pane's input and actions

    /// What a pane's stream reports, worded. `title` names an action as the palette does
    /// (`KeymapStore.title(forAction:)`), never by its id.
    static func stream(_ notice: TerminalStream.Notice, computer name: String, title: (String) -> String) -> String {
        switch notice {
        case .paneChanged: paneChanged
        case .stillReconnecting: stillReconnecting
        case .inputLost: sentUnknown
        case .actionNotSent(let action, let given):
            "Didn't run \(given ?? title(action)). \(notSent(name))"
        case .actionLost(let action, let given):
            "The connection dropped while running \(given ?? title(action)). Check the pane before trying again."
        case .actionRefused(let action, let given, let code):
            "Couldn't run \(given ?? title(action)). \(reason(RexError(code: code, message: ""), computer: name))"
        }
    }

    /// A palette pick that couldn't leave this iPhone.
    static func didNotRun(_ title: String, computer name: String) -> String { "Didn't run \(title). \(notSent(name))" }

    // MARK: An action from a control, a widget or a shortcut (`RunActionModel`)

    /// Nothing was sent.
    static func actionUnreached(_ title: String, computer name: String) -> String { "\(title) didn't run. \(capitalized(name)) can't be reached." }
    static func actionRan(_ title: String, computer name: String) -> String { "\(title) ran on \(name)." }
    static func actionUnknown(_ title: String) -> String { "The connection dropped. \(title) may have run." }
    static func actionGone(_ title: String, computer name: String) -> String { "\(title) isn't on \(name) any more." }
    static let actionComputerGone = "That computer isn't in \(Brand.appName) any more."
    static func actionNeedsDetails(_ title: String) -> String { "\(title) needs details this \(DeviceWord.current) can't fill in." }
    /// The control still has the name the action had before.
    static func actionRenamed(_ old: String, computer name: String) -> String { "This was called \(old). It has changed on \(name)." }
    /// Between the card and its Run.
    static func actionChanged(computer name: String) -> String { "Rex's settings on \(name) just changed. Check the action, then run it." }
    /// Run was tapped, and the app stopped being active before it was sent.
    static let actionLeft = "It didn't run, because you left the app first."
    static let actionPartly = "Part of it may have run. If it works on a pane, open that pane and run it from the command palette."
    static let actionSkipped = "Some of its steps are for the app and were left out."
    /// Something is open that the card can't put away.
    static func actionWaits(_ title: String) -> String { "Close this to run \(title)." }

    // Why an agent waits is worded once, for the app, the widgets and the watch alike:
    // `WatchScreen.words(why:)` and `WatchScreen.sentence(_:why:)` in GlanceModel.

    // MARK: Helpers

    /// A name at the start of a sentence.
    static func capitalized(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }
}
