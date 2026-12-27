import AppIntents
import GlanceModel

/// One of a computer's Rex actions, as the person picks it for a control, a widget or a shortcut:
/// from the list the app wrote (`ActionList`). Compiled into the app as well, whose shortcut takes
/// one (`RunActionIntent`).
struct ActionEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Rex Action"
    static let defaultQuery = ActionQuery()

    let pin: ActionList.Pin

    /// The computer's id and the action's name: never another action in its place.
    var id: String { pin.id }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(pin.link.title)", subtitle: "\(pin.computer ?? ActionList.Pin.gone)")
    }

    /// Looked up now: the system may hold one from when it was picked.
    var now: ActionList.Pin { ActionList.pin(id, in: GlanceStore.shared()?.actions()) ?? pin }
}

struct ActionQuery: EntityQuery {
    /// One that is no longer listed is still given, as not available: left out, the system would
    /// forget what was chosen, also when the action is back a minute later.
    func entities(for identifiers: [String]) async throws -> [ActionEntity] {
        let list = GlanceStore.shared()?.actions()
        return identifiers.compactMap { ActionList.pin($0, in: list).map(ActionEntity.init) }
    }

    func suggestedEntities() async throws -> [ActionEntity] {
        let list = GlanceStore.shared()?.actions()
        return (list?.rows ?? []).compactMap { ActionList.pin($0.link.id, in: list).map(ActionEntity.init) }
    }
}
