import Foundation

/// One (token, generation) pair captured by an outgoing request.
public struct SessionCredential: Sendable, Equatable {
    public let token: String
    public let generation: Int

    public init(token: String, generation: Int) {
        self.token = token
        self.generation = generation
    }
}

/// Owns the live bearer token and the account generation. Every request binds
/// to the generation it was created with, so a response that arrives after an
/// account switch is dropped instead of leaking into the new account.
public actor CredentialSession {
    private let store: TokenStoring
    private var token: String?
    public private(set) var generation: Int = 0

    public init(store: TokenStoring) {
        self.store = store
    }

    /// Adopts a persisted token once per launch. A restored token starts a new
    /// generation so requests issued before the restore cannot win.
    public func restoreFromStore() -> SessionCredential? {
        if let token {
            return SessionCredential(token: token, generation: generation)
        }
        guard let stored = store.load(), !stored.isEmpty else { return nil }
        token = stored
        generation += 1
        return SessionCredential(token: stored, generation: generation)
    }

    public func current() -> SessionCredential? {
        guard let token else { return nil }
        return SessionCredential(token: token, generation: generation)
    }

    public func isCurrent(_ credential: SessionCredential) -> Bool {
        credential.generation == generation
    }

    /// Stores a new token and starts a new account generation.
    public func setToken(_ newToken: String) throws -> SessionCredential {
        try store.save(newToken)
        token = newToken
        generation += 1
        return SessionCredential(token: newToken, generation: generation)
    }

    /// Compare-and-set: stores the token only while the generation still
    /// matches the one the request was issued under, and returns nil when an
    /// identity change (sign-out, account switch, expiry) already happened.
    ///
    /// A sign-in response is a write, not just a UI update: without this check
    /// a login that was still in flight when the user signed out would put the
    /// token back into the keychain, so the next launch would silently restore
    /// a session the user ended.
    public func setToken(_ newToken: String, ifGenerationIs bound: Int) throws
        -> SessionCredential? {
        guard bound == generation else { return nil }
        return try setToken(newToken)
    }

    /// Ends the session: drops the token and invalidates every in-flight
    /// request bound to this generation.
    public func clear() {
        token = nil
        generation += 1
        store.delete()
    }

    /// Clears only while the generation still matches the bound credential, so
    /// a stale 401 from a previous account cannot wipe the token of the
    /// account that signed in afterwards.
    public func clearIfCurrent(_ credential: SessionCredential) {
        guard credential.generation == generation else { return }
        clear()
    }
}
