import SwiftUI

@MainActor
@Observable
public final class AppState {
    // MARK: - Auth State
    public var credentials: OAuthCredentials?
    public var isAuthenticated: Bool { credentials != nil }
    public var accounts: [Account] = []
    public var activeID: String?

    // MARK: - Usage State
    public var usage: UsageResponse?
    public var organizationDetails: OrganizationDetails?
    public var lastUpdated: Date?
    public var isLoading = false
    public var error: AppError?

    // Platform (platform.claude.com) prepaid API credit balance — independent of
    // the claude.ai session. `platformSessionKey` is the host-only sessionKey
    // captured from platform.claude.com (NOT the claude.ai key).
    public var platformSessionKey: String?
    public var platformCredits: PlatformCredits?
    public var platformCreditsIsStale: Bool = false
    public var cachedPlatformOrgId: String?

    /// Authoritative tier from `/organizations/{id}` when available; falls
    /// back to a heuristic on the usage payload during the first-load window.
    public var tier: SubscriptionTier {
        if let details = organizationDetails { return details.tier }
        return (usage?.isMaxTier ?? false) ? .max5x : .pro
    }

    // MARK: - UI State
    public var showingSettings = false
    /// True from the moment an account switch starts until its first usage lands.
    /// The popover keeps the previous account's layout (redacted) meanwhile, so the
    /// panel doesn't collapse to a spinner and spring back a second later.
    public var isSwitchingAccount = false

    // MARK: - Services
    private let keychain: any KeychainServicing
    /// Claude Code CLI's own login. Read-only — see `ClaudeCodeSession`.
    private let claudeCodeKeychain: any KeychainServicing
    private var pollTimer: Timer?
    public var pollInterval: TimeInterval = 300 // 5 minutes
    /// The usage endpoint answers 429 to calls about two minutes apart (seen
    /// 2026-12-24), and a 429 hides the numbers behind an error. A refresh this
    /// soon after the last request for the same account is skipped instead.
    public var minRefreshInterval: TimeInterval = 120
    /// When the last usage request went out, and for which account. Per account
    /// because the limit is per token: switching accounts must still fetch.
    var lastFetch: (id: String, at: Date)?

    func isRefreshThrottled(now: Date = Date()) -> Bool {
        // Only skip when this account's numbers are already on screen. Mid-switch or
        // with nothing loaded, the panel is a placeholder waiting for this fetch.
        guard usage != nil, !isSwitchingAccount,
              let lastFetch, lastFetch.id == activeID else { return false }
        return now.timeIntervalSince(lastFetch.at) < minRefreshInterval
    }

    /// The last 429, and for which account. Unlike the throttle above this holds
    /// even with nothing on screen: v0.0.46 let every tap through in that state,
    /// and each one earned another 429.
    var rateLimitedAt: (id: String, at: Date)?
    private var rateLimitRetry: Task<Void, Never>?

    func isBackingOff(now: Date = Date()) -> Bool {
        guard let rateLimitedAt, rateLimitedAt.id == activeID else { return false }
        return now.timeIntervalSince(rateLimitedAt.at) < minRefreshInterval
    }

    /// Say why there are no numbers. Mid-switch the ones on screen are the previous
    /// account's, so they go rather than appear under the new account's name.
    private func showRateLimited() {
        if isSwitchingAccount { usage = nil; isSwitchingAccount = false }
        error = .rateLimited
    }

    /// A 429 just came back: back off, and try once more when the back-off ends
    /// rather than leaving the panel empty until the next 5-minute poll.
    private func noteRateLimited() {
        if let activeID { rateLimitedAt = (activeID, Date()) }
        showRateLimited()
        rateLimitRetry?.cancel()
        rateLimitRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds((self?.minRefreshInterval ?? 120) + 1))
            guard !Task.isCancelled else { return }
            await self?.refreshUsage()
        }
    }

    private func markFetch() {
        if let activeID { lastFetch = (activeID, Date()) }
    }

    /// `loadNow: false` builds an empty state and leaves the Keychain alone; the
    /// app uses it and then calls `start()`. See there for why.
    public init(keychain: any KeychainServicing = KeychainService(),
                claudeCodeKeychain: any KeychainServicing = SecurityToolKeychain(),
                loadNow: Bool = true) {
        self.keychain = keychain
        self.claudeCodeKeychain = claudeCodeKeychain
        guard loadNow else { return }
        loadCredentials()
        if isAuthenticated {
            // Defer polling start to next run loop to avoid publishing changes during init
            Task { @MainActor [weak self] in
                self?.startPolling()
            }
        }
    }

    /// The app's launch path, in place of loading from `init`.
    ///
    /// Reading the login keychain blocks for as long as macOS keeps a password
    /// prompt on screen, and it shows one whenever the stored item's ACL doesn't
    /// trust this build — an item written by a pre-notarization copy of the app,
    /// say. On the main thread that blocks the first run loop turn, so the status
    /// item never gets drawn and the menu bar just looks empty until the prompt is
    /// answered. Read on a background thread instead and apply the result here.
    public func start() async {
        let keychain = self.keychain
        apply(await Task.detached { Self.readCredentials(from: keychain) }.value)
        if isAuthenticated { startPolling() }
    }

    // MARK: - Computed Display Values

    public var menuBarText: String {
        guard let usage else { return "—%" }
        let pct = Int((usage.fiveHour?.utilization ?? usage.sevenDay.utilization) * 100)
        return "\(pct)%"
    }

    public var menuBarUtilization: Double {
        usage?.fiveHour?.utilization ?? usage?.sevenDay.utilization ?? 0
    }

    public var usageColor: UsageColor {
        usage?.headlineColor ?? .green
    }

    // MARK: - Lifecycle

    nonisolated private static let legacyCredentialsAccount = "credentials"
    nonisolated private static let platformCredentialsAccount = "platform_credentials"

    public func loadCredentials() {
        apply(Self.readCredentials(from: keychain))
    }

    /// Everything `loadCredentials` reads, and nothing it publishes — so `start()`
    /// can run it off the main thread.
    private struct StoredCredentials: Sendable {
        var accounts: [Account] = []
        var activeID: String?
        var platformSessionKey: String?
        /// A real Keychain failure (e.g. macOS denies access because the app's code
        /// signing identity changed since the item was saved) is not the same as no
        /// credentials existing yet — surface it instead of silently looking logged out.
        var locked = false
    }

    nonisolated private static func readCredentials(from keychain: any KeychainServicing) -> StoredCredentials {
        // One-time migration: the pasted claude.ai sessionKey is dead weight now.
        try? keychain.delete(account: legacyCredentialsAccount)
        var stored = StoredCredentials()
        stored.platformSessionKey = try? keychain.retrieve(account: platformCredentialsAccount)
        do {
            let set = try AccountStore.load(from: keychain)
            stored.accounts = set.accounts
            stored.activeID = set.activeID
        } catch {
            stored.locked = true
        }
        return stored
    }

    private func apply(_ stored: StoredCredentials) {
        accounts = stored.accounts
        activeID = stored.activeID
        // Accounts but no live pointer (0.0.35 cleared it when a session expired)
        // must not look like a first run: fall back to the first account.
        if activeAccount == nil { activeID = accounts.first?.id }
        loadActiveCredentials()
        platformSessionKey = stored.platformSessionKey
        if stored.locked { error = .keychainLocked }
    }

    var activeAccount: Account? {
        accounts.first { $0.id == activeID }
    }

    /// Point the session at the (new) active account. Keeping stale usage leaves the
    /// old numbers in place for the redacted mid-switch layout; clearing drops them.
    private func resetSession(keepStaleUsage: Bool) {
        if keepStaleUsage {
            isSwitchingAccount = true
        } else {
            usage = nil
        }
        organizationDetails = nil
        lastUpdated = nil
        error = nil
        loadActiveCredentials()
    }

    /// Load the active account's tokens, or none when its session is known-dead.
    /// A dead account gets the sign-in panel straight away — no redacted layout,
    /// no doomed round trip.
    private func loadActiveCredentials() {
        guard let acct = activeAccount else { credentials = nil; return }
        if acct.expiredAt == nil {
            credentials = acct.credentials
        } else {
            credentials = nil
            usage = nil
            isSwitchingAccount = false
            error = .sessionExpired
        }
    }

    private func persistAccounts() throws {
        try AccountStore.save(AccountSet(accounts: accounts, activeID: activeID), to: keychain)
    }

    public func saveCredentials(_ credentials: OAuthCredentials) throws {
        let id = activeID ?? AccountStore.legacyDefaultID
        let label = accounts.first { $0.id == id }?.label ?? ""
        upsert(Account(id: id, label: label, credentials: credentials))
        activeID = id
        self.credentials = credentials
        try persistAccounts()
    }

    /// Insert or replace an account by id, preserving list order on replace.
    func upsert(_ account: Account) {
        if let i = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[i] = account
        } else {
            accounts.append(account)
        }
    }

    // MARK: - Account switching

    public func switchTo(id: String) {
        guard id != activeID, accounts.contains(where: { $0.id == id }) else { return }
        activeID = id
        // Stale usage deliberately survives: it's the old account's, so it gets
        // redacted rather than shown, but keeping the layout stops the panel
        // resizing twice.
        resetSession(keepStaleUsage: true)
        try? persistAccounts()
        if isAuthenticated { startPolling() } else { stopPolling() }   // expired: no fetch
    }

    public func removeAccount(id: String) {
        accounts.removeAll { $0.id == id }
        if activeID == id {
            activeID = accounts.first?.id
            resetSession(keepStaleUsage: false)
        }
        try? persistAccounts()
        if isAuthenticated { startPolling() } else { stopPolling() }
    }

    /// After the first profile fetch, replace a migrated/default account's
    /// placeholder id+label with the real `account.uuid`/`email`. Idempotent:
    /// no-op once the active account already carries its real identity.
    func reconcileActiveIdentity(_ identity: AccountIdentity) {
        guard let i = accounts.firstIndex(where: { $0.id == activeID }) else { return }
        var acct = accounts[i]
        let needsRekey = acct.id != identity.uuid
        acct.label = identity.email
        if needsRekey {
            // Drop any pre-existing entry for this real uuid (dedup), then rekey.
            accounts.removeAll { $0.id == identity.uuid }
            acct = Account(id: identity.uuid, label: identity.email, credentials: acct.credentials)
        }
        // Re-find the index (dedup removal may have shifted it) and write back.
        if let j = accounts.firstIndex(where: { $0.id == (needsRekey ? activeID : identity.uuid) }) {
            accounts[j] = acct
        } else {
            accounts.append(acct)
        }
        activeID = identity.uuid
        try? persistAccounts()
    }

    /// Wipes every Keychain blob and all in-memory state. No UI calls this —
    /// per-account removal is `removeAccount(id:)`; this survives as the tests'
    /// clean-slate/teardown helper.
    func wipeAllState() {
        AccountStore.clear(from: keychain)
        OAuthService.clear(from: keychain)
        try? keychain.delete(account: Self.legacyCredentialsAccount)
        try? keychain.delete(account: Self.platformCredentialsAccount)
        stopPolling()
        accounts = []
        activeID = nil
        credentials = nil
        usage = nil
        organizationDetails = nil
        error = nil
        platformSessionKey = nil
        platformCredits = nil
        platformCreditsIsStale = false
        cachedPlatformOrgId = nil
    }

    /// Non-destructive recovery: marks the active account expired and drops its
    /// tokens from the session, but keeps it in the list so the switcher can
    /// still reach the others. `organizationDetails` survives for the header.
    func handleSessionExpired() {
        if let i = accounts.firstIndex(where: { $0.id == activeID }) {
            accounts[i].expiredAt = Date()
            try? persistAccounts()
        }
        stopPolling()
        credentials = nil
        usage = nil
        error = .sessionExpired
    }

    // MARK: - Claude Code session

    public static let claudeCodeAccountID = "claude-code"

    var activeIsClaudeCode: Bool { activeAccount?.isClaudeCode == true }
    public var hasClaudeCodeAccount: Bool { accounts.contains { $0.id == Self.claudeCodeAccountID } }

    /// Off the main thread: the first read of another app's item shows a Keychain prompt.
    private func readClaudeCodeCredentials() async -> OAuthCredentials? {
        let cli = claudeCodeKeychain
        return await Task.detached { ClaudeCodeSession.load(from: cli) }.value
    }

    /// Adds (or re-adds) the entry borrowing the CLI's login and makes it active.
    public func addClaudeCodeAccount() async {
        isLoading = true
        defer { isLoading = false }
        error = nil
        guard let tokens = await readClaudeCodeCredentials(), tokens.expiresAt > Date() else {
            error = .claudeCodeStale
            return
        }
        do {
            let profile = try await ClaudeAPIClient.fetchOAuthProfile(accessToken: tokens.accessToken)
            insertClaudeCodeAccount(tokens: tokens, identity: profile.account)
            organizationDetails = profile.organization
            usage = nil
            lastUpdated = nil
            try persistAccounts()
            startPolling()
        } catch {
            self.error = .network(error.localizedDescription)
        }
    }

    /// One login, one entry: an own-OAuth account for the same person is replaced.
    func insertClaudeCodeAccount(tokens: OAuthCredentials, identity: AccountIdentity) {
        accounts.removeAll { $0.id == Self.claudeCodeAccountID }
        dropAccounts(matching: identity)
        accounts.append(Account(id: Self.claudeCodeAccountID, label: identity.email,
                                credentials: tokens, isClaudeCode: true))
        activeID = Self.claudeCodeAccountID
        credentials = tokens
    }

    /// Own-OAuth entries for the person the CLI is logged in as — matched by email
    /// too, since an older entry may carry a different uuid.
    private func dropAccounts(matching identity: AccountIdentity) {
        accounts.removeAll { $0.id != Self.claudeCodeAccountID
            && ($0.id == identity.uuid || $0.label.caseInsensitiveCompare(identity.email) == .orderedSame) }
    }

    /// The borrowed session is never refreshed — rotating its refresh token would
    /// log the CLI out. A dead token keeps the last numbers and waits for the CLI
    /// to renew it; polling continues so the next poll picks that up.
    private func refreshClaudeCodeUsage() async {
        isLoading = true
        defer { isLoading = false; isSwitchingAccount = false }
        guard let creds = await readClaudeCodeCredentials(), creds.expiresAt > Date() else {
            error = .claudeCodeStale
            return
        }
        if let i = accounts.firstIndex(where: { $0.id == activeID }), accounts[i].credentials != creds {
            // New login or a CLI-side refresh: store the snapshot, re-fetch the
            // profile in case `/login` switched to another account.
            if accounts[i].credentials.refreshToken != creds.refreshToken { organizationDetails = nil }
            accounts[i].credentials = creds
            try? persistAccounts()
        }
        credentials = creds
        do {
            markFetch()
            usage = try await ClaudeAPIClient.fetchOAuthUsage(accessToken: creds.accessToken)
            error = nil
            lastUpdated = Date()
            if organizationDetails == nil,
               let profile = try? await ClaudeAPIClient.fetchOAuthProfile(accessToken: creds.accessToken) {
                dropAccounts(matching: profile.account)
                guard let i = accounts.firstIndex(where: { $0.id == activeID }) else { return }
                organizationDetails = profile.organization
                accounts[i].label = profile.account.email
                try? persistAccounts()
            }
            Task { @MainActor [weak self] in await self?.refreshPlatformCredits() }
        } catch APIError.sessionExpired {
            error = .claudeCodeStale
        } catch APIError.rateLimited {
            noteRateLimited()
        } catch {
            lastFetch = nil   // never reached the server: let the retry through
            self.error = .network(error.localizedDescription)
        }
    }

    // MARK: - API Calls

    /// Opens the browser for consent, identifies the account via its profile,
    /// and adds it to the set as the new active account.
    public func signIn() async {
        isLoading = true
        error = nil
        do {
            let tokens = try await OAuthService.signIn()
            let profile = try await ClaudeAPIClient.fetchOAuthProfile(accessToken: tokens.accessToken)
            let account = Account(id: profile.account.uuid,
                                  label: profile.account.email,
                                  credentials: tokens)
            upsert(account)
            activeID = account.id
            credentials = tokens
            organizationDetails = profile.organization
            usage = nil
            lastUpdated = nil
            try persistAccounts()
            startPolling()
        } catch let oauthError as OAuthError {
            error = .oauth(oauthError)
        } catch {
            self.error = .network(error.localizedDescription)
        }
        isLoading = false
    }

    public func refreshUsage() async {
        if isBackingOff() { return showRateLimited() }
        guard !isRefreshThrottled() else { return }
        if activeIsClaudeCode { return await refreshClaudeCodeUsage() }
        guard var creds = credentials else { return }
        isLoading = true
        error = nil
        do {
            if OAuthService.needsRefresh(creds) {
                creds = try await refreshAndSave(creds)
            }
            do {
                markFetch()
                usage = try await ClaudeAPIClient.fetchOAuthUsage(accessToken: creds.accessToken)
            } catch APIError.sessionExpired {
                // The token died early (revoked, or clock skew). Refresh once,
                // retry once; a second failure falls through to the re-login state.
                creds = try await refreshAndSave(creds)
                usage = try await ClaudeAPIClient.fetchOAuthUsage(accessToken: creds.accessToken)
            }
            lastUpdated = Date()
            // Fetch the profile once per session — org name and tier are stable.
            if organizationDetails == nil {
                if let profile = try? await ClaudeAPIClient.fetchOAuthProfile(accessToken: creds.accessToken) {
                    organizationDetails = profile.organization
                    reconcileActiveIdentity(profile.account)
                }
            }
            // Platform credits — no-ops when no platform key is connected.
            Task { @MainActor [weak self] in
                await self?.refreshPlatformCredits()
            }
        } catch APIError.sessionExpired {
            handleSessionExpired()
        } catch is OAuthError {
            // Refresh itself failed — the refresh token is revoked or expired.
            handleSessionExpired()
        } catch APIError.rateLimited {
            noteRateLimited()
        } catch {
            lastFetch = nil   // never reached the server: let the retry through
            self.error = .network(error.localizedDescription)
        }
        isLoading = false
        isSwitchingAccount = false
    }

    private func refreshAndSave(_ creds: OAuthCredentials) async throws -> OAuthCredentials {
        let refreshed = try await OAuthService.refresh(creds)
        try saveCredentials(refreshed)
        return refreshed
    }

    // MARK: - Platform Credits

    /// Apply a successful platform credits fetch — value is updated, stale flag clears.
    func applyPlatformCreditsSuccess(_ credits: PlatformCredits) {
        platformCredits = credits
        platformCreditsIsStale = false
    }

    /// Mark the most recent platform credits fetch as failed. Preserves the last
    /// known value and sets the stale flag if (and only if) we have a value to
    /// display — there is no "stale nothing" state.
    func markPlatformCreditsFetchFailed() {
        if platformCredits != nil {
            platformCreditsIsStale = true
        }
    }

    /// 401/403 from a platform endpoint — clear ONLY the platform side. The
    /// claude.ai OAuth credentials, usage display, and global error state are
    /// untouched. Settings shows "Disconnected · session expired" via the absence
    /// of `platformSessionKey`.
    func applyPlatformSessionExpired() {
        try? keychain.delete(account: Self.platformCredentialsAccount)
        platformSessionKey = nil
        platformCredits = nil
        platformCreditsIsStale = false
        cachedPlatformOrgId = nil
    }

    /// Save a platform-scoped sessionKey to Keychain and trigger an immediate
    /// balance refresh. Called by both the WKWebView capture path and the manual
    /// paste path — they share the same downstream pipeline.
    public func connectPlatform(sessionKey: String) async {
        do {
            try keychain.save(account: Self.platformCredentialsAccount, value: sessionKey)
        } catch {
            self.error = .network(error.localizedDescription)
            return
        }
        platformSessionKey = sessionKey
        cachedPlatformOrgId = nil       // force re-discovery for the new account
        await refreshPlatformCredits()
    }

    /// User-initiated disconnect: drop the Keychain entry, clear all platform state.
    public func disconnectPlatform() {
        try? keychain.delete(account: Self.platformCredentialsAccount)
        platformSessionKey = nil
        platformCredits = nil
        platformCreditsIsStale = false
        cachedPlatformOrgId = nil
    }

    /// Discover the API org (cached for the session) and fetch its prepaid credit
    /// balance. No-op when `platformSessionKey == nil` — the caller does not need
    /// to gate. Network failures are silent: keep the last known value, mark stale.
    /// 401/403 specifically clears the platform key (decision #8 in the v2 spec).
    func refreshPlatformCredits() async {
        guard let key = platformSessionKey else { return }

        if cachedPlatformOrgId == nil {
            do {
                let orgs = try await ClaudeAPIClient.fetchPlatformOrganizations(platformSessionKey: key)
                let apiOrgs = orgs.filter { $0.capabilities?.contains("api") == true }
                cachedPlatformOrgId = apiOrgs.first?.uuid
                if apiOrgs.count > 1 {
                    NSLog("ClaudeBar: multiple platform API orgs found, using first (%@)", apiOrgs.first?.uuid ?? "?")
                }
            } catch is PlatformAuthError {
                applyPlatformSessionExpired()
                return
            } catch {
                markPlatformCreditsFetchFailed()
                return
            }
        }
        guard let orgId = cachedPlatformOrgId else { return }   // No API org for this account

        do {
            if let credits = try await ClaudeAPIClient.fetchPlatformCredits(
                platformSessionKey: key, platformOrgId: orgId
            ) {
                applyPlatformCreditsSuccess(credits)
            } else {
                // permission_error 200 — cached UUID stale or org lost `api`.
                cachedPlatformOrgId = nil
                markPlatformCreditsFetchFailed()
            }
        } catch is PlatformAuthError {
            applyPlatformSessionExpired()
        } catch {
            markPlatformCreditsFetchFailed()
        }
    }

    // MARK: - Polling

    public func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.refreshUsage() }
        }
        // Also fetch immediately
        Task { await refreshUsage() }
    }

    public func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        rateLimitRetry?.cancel()
    }

}

public enum AppError: Equatable {
    case api(APIError)
    case oauth(OAuthError)
    case sessionExpired
    case rateLimited
    case network(String)
    case keychainLocked
    case claudeCodeStale

    public var message: String {
        switch self {
        case .sessionExpired: return String(localized: "error.sessionExpired", bundle: .module)
        case .rateLimited: return String(localized: "error.rateLimited", bundle: .module)
        case .api(let e): return String(localized: "error.api \(e.displayMessage)", bundle: .module)
        case .oauth(let e): return e.displayMessage
        case .network(let msg): return msg
        case .keychainLocked: return String(localized: "error.keychainLocked", bundle: .module)
        case .claudeCodeStale: return String(localized: "error.claudeCodeStale", bundle: .module)
        }
    }
}
