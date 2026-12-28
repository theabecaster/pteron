import Foundation

/// What a phone remembers of the computers it reaches over SSH, one store for every connection of
/// the app: a changed host key or a refused sign-in seen by one ends the attempts of all, a watch
/// action's too. It outlives the app's process, since iOS ends the app while it is away and a
/// launch must not offer a refused key again. Called from the main actor and from connections'
/// event loops.
public protocol SSHMemory: AnyObject, Sendable {
    func pin(host: String, port: Int) -> HostPin
    /// The computer there showed `key` and not the trusted one: `pin` is `.changed(key)` from now on.
    func keyChanged(host: String, port: Int, to key: HostKey)

    /// Why this user isn't signed in there again until the person acts, nil when nothing stops it.
    func signInStop(host: String, port: Int, user: String) -> SignInStop?
    /// Nil when a sign-in worked, or the person asks for another try or signs in anew.
    func setSignInStop(_ stop: SignInStop?, host: String, port: Int, user: String)
}

/// How a sign-in ended that must not be tried again by itself: each further try of the same key or
/// password brings the computer nearer to locking the account.
public enum SignInStop: String, Codable, Sendable {
    /// The computer said no.
    case refused
    /// The computer hung up once it had the key or the password, which is how some say no.
    case cut
}

/// One computer's part of the memory, as a link and its transport ask it.
struct SignInGate: Sendable {
    let place: SSHPlace
    let memory: any SSHMemory

    /// Why nothing is dialled until the person does something. A host nobody trusts yet is
    /// dialled: its key is what the person has to look at.
    func standstill() -> SSHFailure? {
        if case .changed(let key) = memory.pin(host: place.host, port: place.port) { return .hostKeyChanged(key) }
        switch memory.signInStop(host: place.host, port: place.port, user: place.user) {
        case .refused: return .signInRefused
        case .cut: return .signInCut
        case nil: return nil
        }
    }

    /// Only a change is written: the store is the Keychain.
    func stop(_ stop: SignInStop?) {
        guard memory.signInStop(host: place.host, port: place.port, user: place.user) != stop else { return }
        memory.setSignInStop(stop, host: place.host, port: place.port, user: place.user)
    }
}
