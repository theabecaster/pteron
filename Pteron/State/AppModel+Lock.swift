import Foundation

/// Require Face ID: the cover, and what the app tells its widgets, the watch, Notification Center
/// and each Beacon while the setting is on (docs/architecture.md, Require Face ID).
extension AppModel {
    /// Called once, by `init`. With the setting off it only stores closures.
    func connectLock() {
        lock.changed = { [weak self] in
            guard let self else { return }
            self.lockCover.update()
            if self.lock.hides { self.leavesLaunchTab() }
            if self.lock.state == .locked {
                for w in self.windows {
                    w.answers.locked()
                    w.choices.locked()
                    w.root.locked()
                }
            }
        }
        lock.awayChanged = { [weak self] in self?.lockCover.update() }
        glance.redacts = { [prefs] in prefs.requireFaceID }
        actionList.redacts = { [prefs] in prefs.requireFaceID }
        choiceAnswers.locks = { [lock] in lock.locks }
        root.locks = { [lock] in lock.locks }
        actions.refuses = { [prefs] in prefs.requireFaceID }
        push.reconciler.textHidden = { [weak self] id in
            guard let self, let s = self.server(id) else { return }
            Task { await self.tidy.clearWords(from: NotificationTidy.Server(id: id.uuidString, url: s.config.url, hostName: s.hostName)) }
        }
        lock.start()
    }

    /// Turns the setting on or off, once the person has shown it is them. False: it stays as it
    /// was.
    func requireFaceID(_ on: Bool) async -> Bool {
        guard on != prefs.requireFaceID, await lock.turn(on: on) == .passed else { return false }
        prefs.requireFaceID = on
        push.textHidingChanged()
        await glance.redactionChanged()
        await actionList.flush()
        await share.write().value
        if on, share.namesLeft { lock.whenOpen(.list) { Notice.shared.show(Messages.sharedNamesLeft) } }
        if on { await tidy.clearWords() }
        return true
    }
}
