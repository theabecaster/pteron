import Foundation
import GlanceModel
import RexKit

/// The names that moved to `WindowModel`, for views that still ask the app. They go once every view
/// has its own window.
extension AppModel {
    var lastCommand: CommandRequest? { front.lastCommand }
    var selection: Selection? {
        get { front.selection }
        set { front.selection = newValue }
    }
    var openRequest: OpenRequest? {
        get { front.openRequest }
        set { front.openRequest = newValue }
    }
    var current: (server: ServerConnection, view: SessionView, window: WindowInfo)? { front.current }
    var currentPlace: NavPlace? { front.currentPlace }
    var navHistory: NavHistory { front.navHistory }
    var autoSelected: Selection? { front.autoSelected }
    var autoSelectInputs: [WindowModel.AutoSelectInput] { front.autoSelectInputs }
    var undoCloseServer: ServerConnection? { front.undoCloseServer }
    var launchHold: Bool {
        get { front.launchHold }
        set { front.launchHold = newValue }
    }
    var palette: GoToCenter { front.palette }
    var answers: LastAnswers { front.answers }
    var goTo: GoToModel? {
        get { front.goTo }
        set { front.goTo = newValue }
    }
    var showSettings: Bool {
        get { front.showSettings }
        set { front.showSettings = newValue }
    }
    var settingsStart: SettingsPage? {
        get { front.settingsStart }
        set { front.settingsStart = newValue }
    }
    var agentsShown: Bool {
        get { front.agentsShown }
        set { front.agentsShown = newValue }
    }
    var portsShown: UUID? {
        get { front.portsShown }
        set { front.portsShown = newValue }
    }
    var newTask: NewTaskModel? {
        get { front.newTask }
        set { front.newTask = newValue }
    }
    var runAction: RunActionModel? {
        get { front.runAction }
        set { front.runAction = newValue }
    }
    var actionHeld: Task<Void, Never>? { front.actionHeld }
    var actionCovered: @MainActor () -> Bool {
        get { front.actionCovered }
        set { front.actionCovered = newValue }
    }
    var boardShown: Bool {
        get { front.boardShown }
        set { front.boardShown = newValue }
    }
    var showPairing: Bool {
        get { front.showPairing }
        set { front.showPairing = newValue }
    }
    var coverShown: Bool { front.coverShown }
    var pairingStart: WindowModel.PairingStart? {
        get { front.pairingStart }
        set { front.pairingStart = newValue }
    }
    typealias PairingStart = WindowModel.PairingStart
    var guide: OnboardingStart? {
        get { front.guide }
        set { front.guide = newValue }
    }

    func perform(_ command: RexCommand) { front.perform(command) }
    func claim(_ r: CommandRequest) -> Bool { front.claim(r) }
    func select(_ server: ServerConnection, session: String, window: String, block: String? = nil, byUser: Bool = true) {
        front.select(server, session: session, window: window, block: block, byUser: byUser)
    }
    @discardableResult
    func openPane(_ s: ServerConnection, session: String, window: String?, block: String?, compose: Bool = false) -> Bool {
        front.openPane(s, session: session, window: window, block: block, compose: compose)
    }
    func closedTab(_ sel: Selection) { front.closedTab(sel) }
    func autoSelect() { front.autoSelect() }
    func launchHoldTaken() { front.launchHoldTaken() }
    func canNavigate(back: Bool) -> Bool { front.canNavigate(back: back) }
    @discardableResult
    func navigate(back: Bool) -> Bool { front.navigate(back: back) }
    func openSettings(at page: SettingsPage) { front.openSettings(at: page) }
    func showAgents() { front.showAgents() }
    func showPorts(_ id: UUID) { front.showPorts(id) }
    func showNewTask() { front.showNewTask() }
    func closeNewTask(discarding: Bool = false) { front.closeNewTask(discarding: discarding) }
    func openAction(_ link: ActionLink, clock: OpenWaiting.Clock = .system) { front.openAction(link, clock: clock) }
    func leftAction() { front.leftAction() }
    func startPairing(prefilled address: URL, name: String? = nil, guessed: Bool = false) {
        front.startPairing(prefilled: address, name: name, guessed: guessed)
    }
    func preparePairing(typed url: URL, name: String) { front.preparePairing(typed: url, name: name) }
    func prepareSamplePairing() { front.prepareSamplePairing() }
    func openGuide() { front.openGuide() }
    func closeGuide() { front.closeGuide() }
    func newTab(_ server: ServerConnection, session: String, from pane: String? = nil) async -> Selection? {
        await front.newTab(server, session: session, from: pane)
    }
    func addTab(_ server: ServerConnection, session: String, from pane: String? = nil) {
        front.addTab(server, session: session, from: pane)
    }
}
