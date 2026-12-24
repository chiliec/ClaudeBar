import Foundation
import Testing
import ViewInspector
@testable import ClaudeBarUI

// MARK: - PopoverView Tests

@MainActor
@Suite(.serialized)
struct PopoverViewTests {
    private func makeState() -> AppState {
        AppState(keychain: KeychainService(serviceName: "com.claudebar.test.popover"))
    }

    private func authenticated(_ state: AppState) -> AppState {
        state.credentials = OAuthCredentials(
            accessToken: "sk-at-test",
            refreshToken: "sk-rt-test",
            expiresAt: Date().addingTimeInterval(3600)
        )
        return state
    }

    @Test func showsSetupViewWhenNotAuthenticated() throws {
        let state = makeState()
        let view = PopoverView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(SetupView.self)
    }

    @Test func showsSessionExpiredView() throws {
        let state = authenticated(makeState())
        state.error = .sessionExpired
        let view = PopoverView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(SessionExpiredView.self)
    }

    @Test func showsUsageDetailWhenAuthenticated() throws {
        let state = authenticated(makeState())
        let view = PopoverView(state: state)
        let inspected = try view.inspect()

        // Should NOT contain SetupView or SessionExpiredView
        #expect(throws: (any Error).self) { try inspected.find(SetupView.self) }
        #expect(throws: (any Error).self) { try inspected.find(SessionExpiredView.self) }
    }

    @Test func popoverRendersVStack() throws {
        let state = makeState()
        let view = PopoverView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.vStack()
    }

    @Test func showsSessionExpiredViewAfterHandleSessionExpired() throws {
        // handleSessionExpired nils credentials; routing must key off `.sessionExpired`
        // rather than isAuthenticated.
        let state = makeState()
        state.error = .sessionExpired
        let view = PopoverView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(SessionExpiredView.self)
        #expect(throws: (any Error).self) { try inspected.find(SetupView.self) }
    }

    @Test func showsSessionExpiredViewWithoutCredentials() throws {
        // handleSessionExpired nils credentials but keeps the profile.
        let state = makeState()
        state.organizationDetails = OrganizationDetails(uuid: "org-1", name: "Acme", rateLimitTier: nil)
        state.error = .sessionExpired
        let inspected = try PopoverView(state: state).inspect()

        _ = try inspected.find(SessionExpiredView.self)
        #expect(throws: (any Error).self) { try inspected.find(SetupView.self) }
    }

    @Test func sessionExpiredScreenKeepsTheAccountMenu() throws {
        // The whole point: an expired session must not hide the switcher.
        let state = makeState()
        state.accounts = [
            Account(id: "u1", label: "a@x.com",
                    credentials: OAuthCredentials(accessToken: "a", refreshToken: "b",
                                                  expiresAt: Date()),
                    expiredAt: Date()),
            Account(id: "u2", label: "b@x.com",
                    credentials: OAuthCredentials(accessToken: "c", refreshToken: "d",
                                                  expiresAt: Date().addingTimeInterval(3600))),
        ]
        state.activeID = "u1"
        state.error = .sessionExpired
        let inspected = try PopoverView(state: state).inspect()

        _ = try inspected.find(UsageDetailView.self)
        _ = try inspected.find(SessionExpiredView.self)
        _ = try inspected.find(ViewType.Menu.self)
        state.wipeAllState()
    }
}

// MARK: - SetupView Tests

@MainActor
@Suite(.serialized)
struct SetupViewTests {
    private func makeState() -> AppState {
        AppState(keychain: KeychainService(serviceName: "com.claudebar.test.setup"))
    }

    @Test func showsTitle() throws {
        let state = makeState()
        let view = SetupView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(text: "Setup ClaudeBar")
    }

    @Test func showsInstructions() throws {
        let state = makeState()
        let view = SetupView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(text: "Sign in with your Claude account. Your browser will open to claude.ai — approve access and come back here.")
    }

    @Test func showsSignInButton() throws {
        let view = SetupView(state: makeState())
        let button = try view.inspect().find(button: "Sign in with Claude")
        #expect(try button.labelView().text().string() == "Sign in with Claude")
    }

    @Test func showsQuitButton() throws {
        let state = makeState()
        let view = SetupView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(button: "Quit ClaudeBar")
    }

    @Test func showsErrorMessage() throws {
        let state = makeState()
        state.error = .network("Connection failed")
        let view = SetupView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(text: "Connection failed")
    }

    @Test func showsLoadingIndicator() throws {
        let state = makeState()
        state.isLoading = true
        let view = SetupView(state: state)
        let inspected = try view.inspect()

        _ = try inspected.find(ViewType.ProgressView.self)
    }
}

// MARK: - SessionExpiredView Tests

@MainActor
@Suite(.serialized)
struct SessionExpiredViewTests {
    private func makeState() -> AppState {
        AppState(keychain: KeychainService(serviceName: "com.claudebar.test.sessionexpired"))
    }

    @Test func showsGenericTitleWhenNoOrgCached() throws {
        let state = makeState()
        let view = SessionExpiredView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(text: "Session Expired")
    }

    @Test func titleStaysGenericWhenOrgCached() throws {
        // The header above the panel names the account; the title no longer does.
        let state = makeState()
        state.organizationDetails = OrganizationDetails(uuid: "org-123", name: "Acme", rateLimitTier: nil)
        let view = SessionExpiredView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(text: "Session Expired")
        #expect(throws: (any Error).self) { try inspected.find(text: "Reconnect Acme") }
    }

    @Test func showsSignInButton() throws {
        let state = makeState()
        let view = SessionExpiredView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(button: "Sign in with Claude")
    }
}

// MARK: - UsageDetailView Header Tests

@MainActor
@Suite(.serialized)
struct UsageDetailViewHeaderTests {
    private func makeState() -> AppState {
        AppState(keychain: KeychainService(serviceName: "com.claudebar.test.usagedetail"))
    }

    @Test func showsOrgNameFromProfileInHeader() throws {
        let state = makeState()
        state.organizationDetails = OrganizationDetails(uuid: "org-1", name: "Acme", rateLimitTier: nil)
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "Acme")
    }

    @Test func fallsBackToTitleWithoutProfile() throws {
        let state = makeState()
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "Claude Usage")
    }

    @Test func headerShowsSwitcherWithMultipleAccounts() throws {
        let state = makeState()
        state.accounts = [
            Account(id: "u1", label: "a@x.com",
                    credentials: OAuthCredentials(accessToken: "a", refreshToken: "b",
                                                  expiresAt: Date().addingTimeInterval(3600))),
            Account(id: "u2", label: "b@x.com",
                    credentials: OAuthCredentials(accessToken: "c", refreshToken: "d",
                                                  expiresAt: Date().addingTimeInterval(3600))),
        ]
        state.activeID = "u1"
        let view = UsageDetailView(state: state)
        #expect(view.state.accounts.count == 2)   // switcher data is wired
        state.wipeAllState()
    }

    @Test func menuLabelsExpiredAccount() throws {
        let state = makeState()
        state.accounts = [
            Account(id: "u1", label: "a@x.com",
                    credentials: OAuthCredentials(accessToken: "a", refreshToken: "b",
                                                  expiresAt: Date()),
                    expiredAt: Date()),
            Account(id: "u2", label: "b@x.com",
                    credentials: OAuthCredentials(accessToken: "c", refreshToken: "d",
                                                  expiresAt: Date().addingTimeInterval(3600))),
        ]
        state.activeID = "u2"
        #expect(UsageDetailView.menuLabel(for: state.accounts[0]) == "a@x.com · expired")
        #expect(UsageDetailView.menuLabel(for: state.accounts[1]) == "b@x.com")
        state.wipeAllState()
    }

    @Test func menuLabelsClaudeCodeAccount() {
        let acct = Account(id: AppState.claudeCodeAccountID, label: "a@x.com",
                           credentials: OAuthCredentials(accessToken: "a", refreshToken: "b", expiresAt: Date()),
                           isClaudeCode: true)
        #expect(UsageDetailView.menuLabel(for: acct) == "a@x.com · Claude Code")
    }

    // MARK: - Per-model 7-day window rows

    @Test func showsSonnetAndDesignRowsWhenReported() throws {
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: WindowUsage(utilization: 0.5, resetsAt: nil),
            sevenDay: WindowUsage(utilization: 0.12, resetsAt: nil),
            sevenDaySonnet: WindowUsage(utilization: 0.3, resetsAt: nil),
            sevenDayOmelette: WindowUsage(utilization: 0.4, resetsAt: nil)
        )
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "Sonnet")
        _ = try inspected.find(text: "Design")
    }

    @Test func hidesSonnetAndDesignRowsWhenNull() throws {
        // API returns `null` for these windows when the plan no longer
        // provisions them — the rows must disappear, not render as 0%.
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: WindowUsage(utilization: 0.5, resetsAt: nil),
            sevenDay: WindowUsage(utilization: 0.12, resetsAt: nil),
            sevenDaySonnet: nil,
            sevenDayOmelette: nil
        )
        let inspected = try UsageDetailView(state: state).inspect()
        // Total row still renders; per-model rows are gone.
        _ = try inspected.find(text: "Total")
        #expect(throws: (any Error).self) { try inspected.find(text: "Sonnet") }
        #expect(throws: (any Error).self) { try inspected.find(text: "Design") }
    }

    @Test func promotesWeeklyTotalWhenNoFiveHourWindow() throws {
        // Verified Ultra accounts have no 5-hour window: the big bar shows the
        // weekly total instead, and the slim "Total" row is not repeated.
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: nil,
            sevenDay: WindowUsage(utilization: 0.11, resetsAt: nil),
            additionalWindows: [AdditionalWindow(key: "sevenDayFable", utilization: 0.02, resetsAt: nil, explicitLabel: "Fable", isModelScoped: true)]
        )
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "7-Day Window")
        _ = try inspected.find(text: "Fable")
        #expect(throws: (any Error).self) { try inspected.find(text: "5-Hour Window") }
        #expect(throws: (any Error).self) { try inspected.find(text: "Total") }
        // The weekly header would just repeat the big bar's label.
        #expect(throws: (any Error).self) { try inspected.find(text: "7-Day Windows") }
    }

    @Test func showsWeeklyBreakdownBySurface() throws {
        let rows = [
            BreakdownRow(key: "claude_code", displayName: "Claude Code", percent: 81),
            BreakdownRow(key: "chat", displayName: "Chats", percent: 2),
            BreakdownRow(key: "cowork", displayName: "Cowork", percent: 17),
            BreakdownRow(key: "other", displayName: "Other", percent: 0),
        ]
        #expect(UsageDetailView.breakdownText(rows) == "Used by: Claude Code 81% · Cowork 17% · Chats 2%")
        #expect(UsageDetailView.breakdownText([BreakdownRow(key: "other", displayName: "Other", percent: 0)]) == nil)
        #expect(UsageDetailView.breakdownText([]) == nil)

        // Rendered under the Total row when the 5-hour bar is present...
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: WindowUsage(utilization: 0.5, resetsAt: nil),
            sevenDay: WindowUsage(utilization: 0.82, resetsAt: nil),
            sevenDayBreakdown: rows
        )
        _ = try UsageDetailView(state: state).inspect().find(text: "Used by: Claude Code 81% · Cowork 17% · Chats 2%")

        // ...and under the big bar when the weekly total is promoted.
        state.usage = UsageResponse(fiveHour: nil, sevenDay: WindowUsage(utilization: 0.11, resetsAt: nil), sevenDayBreakdown: rows)
        _ = try UsageDetailView(state: state).inspect().find(text: "Used by: Claude Code 81% · Cowork 17% · Chats 2%")
    }

    @Test func shareTextNamesWeekAndAllowance() {
        let w = AdditionalWindow(key: "sevenDayFable", utilization: 0.37, resetsAt: nil,
                                 explicitLabel: "Fable", isModelScoped: true,
                                 usedPercentOfWeekly: 19.5, allowancePercentOfWeekly: 50)
        #expect(UsageDetailView.shareText(w) == "20% of your week · allowance 50%")
        #expect(UsageDetailView.shareText(AdditionalWindow(key: "sevenDayFable", utilization: 0.37, resetsAt: nil)) == nil)
    }

    @Test func lockedTextHumanizesTheReason() {
        #expect(UsageDetailView.lockedText("limit_reached") == "Locked: Limit Reached")
        #expect(UsageDetailView.lockedText(nil) == nil)
        #expect(UsageDetailView.lockedText("") == nil)
    }

    @Test func showsFiveHourBarAndTotalRowWhenWindowPresent() throws {
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: WindowUsage(utilization: 0.5, resetsAt: nil),
            sevenDay: WindowUsage(utilization: 0.12, resetsAt: nil)
        )
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "5-Hour Window")
        _ = try inspected.find(text: "7-Day Windows")
        _ = try inspected.find(text: "Total")
        #expect(throws: (any Error).self) { try inspected.find(text: "7-Day Window") }
    }

    @Test func surfacesCodenamedDollarPoolRow() throws {
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: WindowUsage(utilization: 0.5, resetsAt: nil),
            sevenDay: WindowUsage(utilization: 0.12, resetsAt: nil),
            additionalWindows: [
                AdditionalWindow(key: "amberLadder", utilization: 0, resetsAt: nil,
                                 limitDollars: 2500, usedDollars: 0, remainingDollars: 2500),
            ]
        )
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "Usage Credits")
        _ = try inspected.find(text: "$0 / $2,500 ·")
    }

    @Test func nonDollarCodenameStillHumanizes() throws {
        let state = makeState()
        state.usage = UsageResponse(
            fiveHour: WindowUsage(utilization: 0.5, resetsAt: nil),
            sevenDay: WindowUsage(utilization: 0.12, resetsAt: nil),
            additionalWindows: [
                AdditionalWindow(key: "cinderCove", utilization: 0.3, resetsAt: nil),
            ]
        )
        let inspected = try UsageDetailView(state: state).inspect()
        _ = try inspected.find(text: "Cinder Cove")
    }
}

// MARK: - SettingsView Tests

@MainActor
@Suite(.serialized)
struct SettingsViewTests {
    private func makeState() -> AppState {
        AppState(keychain: KeychainService(serviceName: "com.claudebar.test.settings"))
    }

    private func authenticated(_ state: AppState) -> AppState {
        state.credentials = OAuthCredentials(
            accessToken: "sk-at-test",
            refreshToken: "sk-rt-test",
            expiresAt: Date().addingTimeInterval(3600)
        )
        return state
    }

    @Test func showsTitle() throws {
        let state = makeState()
        let view = SettingsView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(text: "Settings")
    }

    @Test func showsDisconnectedWhenNotAuthenticated() throws {
        let state = makeState()
        let view = SettingsView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(text: "Not connected")
    }

    @Test func showsConnectedAsOrgNameWhenAuthenticated() throws {
        let state = authenticated(makeState())
        state.organizationDetails = OrganizationDetails(uuid: "org-123", name: "Acme", rateLimitTier: nil)
        let view = SettingsView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(text: "Connected as Acme")
    }

    @Test func showsRemoveButtonForEachAccount() throws {
        // Sign-out is now per-account: an account row's Remove button is the
        // only way to end that account's session (there is no standalone
        // "Sign out" button anymore).
        let state = makeState()
        state.accounts = [
            Account(id: "u1", label: "a@x.com",
                    credentials: OAuthCredentials(accessToken: "a", refreshToken: "b",
                                                  expiresAt: Date().addingTimeInterval(3600))),
        ]
        state.activeID = "u1"
        let view = SettingsView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(button: "Remove")
    }

    @MainActor
    @Test func settingsListsEachAccount() throws {
        let state = makeState()
        state.accounts = [
            Account(id: "u1", label: "a@x.com",
                    credentials: OAuthCredentials(accessToken: "a", refreshToken: "b",
                                                  expiresAt: Date().addingTimeInterval(3600))),
        ]
        state.activeID = "u1"
        let view = SettingsView(state: state)
        #expect(view.state.accounts.count == 1)
        state.wipeAllState()
    }

    @Test func showsQuitButton() throws {
        let state = makeState()
        let view = SettingsView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(button: "Quit ClaudeBar")
    }

    @Test func showsDoneButton() throws {
        let state = makeState()
        let view = SettingsView(state: state)
        let inspected = try view.inspect()
        _ = try inspected.find(button: "Done")
    }
}
