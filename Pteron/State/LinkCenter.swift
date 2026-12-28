import Foundation
import Observation
import RexKit
import UIKit

/// Links that programs ask this app to open (`client.url.open`, which `rex open` and `$BROWSER`
/// in a pane send to the app that owns it): one short notice over the pane that asked, with the
/// link's host and Open. Nothing opens until the person taps (docs/terminal.md, Links a
/// program opens).
///
/// The program gets its answer in the turn the request arrives: taken once the notice shows or
/// waits for a sheet to go, refused with the reason when it won't show. It never waits for the
/// tap, since the server gives up after 10 s and holds its next request behind this one.
@MainActor
@Observable
final class LinkCenter {
    /// Where the request came from, as the app's own views have it: the request's own
    /// `session_id` is unchecked.
    struct Place: Equatable {
        var serverID: UUID
        var sessionID: String
        var blockID: String
        /// The computer's own ports can be reached from this pane: it is a terminal on the
        /// server's own computer, and the server makes dial tunnels.
        var reachesPorts = true
        var isSample = false
    }

    struct Item: Equatable, Identifiable {
        let id: Int
        let place: Place
        let link: OpenLink
    }

    /// What a tapped link needs.
    enum Way: Equatable {
        /// The system's browser.
        case browser
        /// A page of the computer's own, through Ports.
        case port
        /// A sign-in page in the app, which comes back to this port on the computer.
        case signIn(OpenLink.Callback)
    }

    /// What is over the app's screen now, and which panes are on it.
    struct Screen: Equatable {
        var active = true
        var panes: Set<String> = []
        /// A sheet, the palette, the setup guide or the agent board is over the panes.
        var covered = false
    }

    /// How long the notice shows.
    static let lifetime: TimeInterval = 10
    /// The same with VoiceOver, which has to be moved to it.
    static let spokenLifetime: TimeInterval = 30
    /// Taps this soon after the notice appears do nothing: they were meant for the terminal.
    static let settles: TimeInterval = 0.7
    /// How long a link waits for a sheet to go.
    static let holds: TimeInterval = 60

    /// The notice on screen. One at a time: a newer link takes its place.
    private(set) var shown: Item?
    /// The newest link that came while something covered the pane.
    @ObservationIgnored private(set) var held: (item: Item, since: Date)?
    @ObservationIgnored private var settledAt = Date.distantFuture
    @ObservationIgnored private var limiter = LinkLimiter()
    @ObservationIgnored private var lastID = 0
    @ObservationIgnored private var hide: Task<Void, Never>?
    @ObservationIgnored private var waiting: Task<Void, Never>?

    /// For the pane a request names.
    @ObservationIgnored var screen: @MainActor (String) -> Screen = { _ in Screen() }
    @ObservationIgnored var open: @MainActor (Item, Way) -> Void = { _, _ in }
    /// Whether the computer's ports can be reached from the place now.
    @ObservationIgnored var reaches: @MainActor (Place) -> Bool = { $0.reachesPorts }
    @ObservationIgnored var notify: @MainActor (String) -> Void = { Notice.shared.show($0, style: .neutral) }
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }
    @ObservationIgnored var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    @ObservationIgnored var announce: @MainActor (String) -> Void = {
        if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: $0) }
    }

    #if DEBUG
    /// `-openLinks YES`: Open is tapped as soon as it may be, where no one can tap.
    @ObservationIgnored var opensByItself = false
    #endif

    // MARK: A request

    /// Answers a request. `place`: the pane it names, nil when the app doesn't know one.
    func receive(_ request: PerformRequest, place: Place?) -> PerformRequest.Answer {
        guard request.action == OpenLink.action, place?.isSample != true else { return .unknownAction }
        let link: OpenLink
        do { link = try OpenLink(args: request.args) } catch { return .refused(error.message) }
        guard let place else { return .refused(Self.offScreen) }
        if case .failure(let why) = Self.way(link, place) { return .refused(why.message) }
        let screen = self.screen(place.blockID)
        guard screen.active, screen.panes.contains(place.blockID) else { return .refused(Self.offScreen) }
        guard limiter.take(now: now()) else { return .refused("Too many links in a minute. Try again later.") }
        lastID += 1
        let item = Item(id: lastID, place: place, link: link)
        if screen.covered {
            hold(item)
        } else {
            show(item)
        }
        return .done
    }

    static let offScreen = "The pane isn't on screen in this app."

    struct NoWay: Error, Equatable { var message: String }

    /// How the link opens, or why the app can't open it so that it works. Known before the
    /// notice shows, so its Open is never a dead end the program could have been told about.
    static func way(_ link: OpenLink, _ place: Place) -> Result<Way, NoWay> {
        if link.isLoopback {
            // On this phone the address would be the phone itself.
            guard place.reachesPorts, let page = LocalhostLink(link.url) else {
                return .failure(NoWay(message: "This app can't reach \(link.shown) on that computer."))
            }
            if PortRules.debuggerPorts.contains(page.port) { return .failure(NoWay(message: "Debugger ports don't open in this app.")) }
            return .success(.port)
        }
        guard let back = link.callback else { return .success(.browser) }
        // The phone's listener is on 127.0.0.1, above 1024.
        guard place.reachesPorts, ["localhost", "127.0.0.1"].contains(back.host), (1025...65_535).contains(back.port),
              !PortRules.debuggerPorts.contains(back.port) else {
            return .failure(NoWay(message: "This sign-in comes back to port \(back.port) on the computer, which this app can't pass on."))
        }
        return .success(.signIn(back))
    }

    // MARK: The notice

    private func show(_ item: Item) {
        dropHeld()
        shown = item
        settledAt = now().addingTimeInterval(Self.settles)
        announce("Link to \(item.link.shown)")
        hide?.cancel()
        let time = UIAccessibility.isVoiceOverRunning ? Self.spokenLifetime : Self.lifetime
        hide = Task { [weak self, sleep] in
            do { try await sleep(time) } catch { return }
            self?.end(item.id)
        }
        #if DEBUG
        guard opensByItself else { return }
        Task { [weak self, sleep] in
            try? await sleep(Self.settles + 1)
            NSLog("LINK_OPEN %@ %@", item.link.shown, "\(self?.tapped(item.id) ?? false)")
        }
        #endif
    }

    /// The notice came on screen, perhaps later than it was shown (its tab was swiped back):
    /// taps count only once it has been there a moment.
    func appeared(_ id: Int) {
        guard shown?.id == id else { return }
        settledAt = now().addingTimeInterval(Self.settles)
    }

    /// Open was tapped. True when the link opens.
    @discardableResult
    func tapped(_ id: Int) -> Bool {
        guard let item = shown, item.id == id, now() >= settledAt else { return false }
        end(id)
        // Read again: the server may have come back without tunnels since the link arrived, and a
        // localhost link must never go to this phone's own browser.
        var place = item.place
        place.reachesPorts = reaches(place)
        guard case .success(let way) = Self.way(item.link, place) else {
            notify("Couldn't open \(item.link.shown). Try again.")
            return false
        }
        open(item, way)
        return true
    }

    /// The notice itself was tapped, which puts it away as any notice.
    func dismiss(_ id: Int) {
        guard now() >= settledAt else { return }
        end(id)
    }

    private func end(_ id: Int) {
        guard shown?.id == id else { return }
        hide?.cancel()
        hide = nil
        shown = nil
    }

    /// The app left the screen, and nobody saw what was up or waiting.
    func clear() {
        if let shown { end(shown.id) }
        dropHeld()
    }

    // MARK: Under a sheet

    private func hold(_ item: Item) {
        // The notice under the sheet is an older link.
        if let shown { end(shown.id) }
        held = (item, now())
        guard waiting == nil else { return }
        waiting = Task { [weak self, sleep] in
            while true {
                do { try await sleep(1) } catch { return }
                guard let self, self.offerHeld() else { return }
            }
        }
    }

    /// Shows the held link once nothing covers its pane. False when none is held any more.
    private func offerHeld() -> Bool {
        guard let held else { return false }
        let screen = self.screen(held.item.place.blockID)
        if screen.active, !screen.covered, screen.panes.contains(held.item.place.blockID) {
            show(held.item)
            return false
        }
        if now().timeIntervalSince(held.since) < Self.holds, screen.active, screen.covered { return true }
        dropHeld()
        return false
    }

    private func dropHeld() {
        held = nil
        waiting?.cancel()
        waiting = nil
    }
}
