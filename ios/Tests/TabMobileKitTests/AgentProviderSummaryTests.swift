import Foundation
import TabProtocol
import XCTest
@testable import TabMobileKit

/// What Settings shows for each of a Mac's coding agents, and the action it offers.
final class AgentProviderSummaryTests: XCTestCase {
    private let claude = AgentProviderConfig(id: "claude", kind: .claude)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func summary(_ health: AgentProviderHealth?, maintenance: AgentProviderMaintenance? = nil,
                         provider: AgentProviderConfig? = nil, checking: Bool = false) -> AgentProviderSummary {
        let provider = provider ?? claude
        let state = AgentProvidersState(settings: AgentProviderSettings(providers: [provider]),
                                        health: health.map { [$0] } ?? [],
                                        maintenance: maintenance.map { [$0] } ?? [])
        return AgentProviderSummary(provider, in: state, checking: checking)
    }

    func testOffBeforeAnythingElse() {
        var off = claude
        off.enabled = false
        let result = summary(AgentProviderHealth(provider: "claude", installed: false, checkedAt: now), provider: off)
        XCTAssertEqual(result.level, .off)
        XCTAssertNil(result.action)
    }

    func testCheckingWithoutAResultOrWhileAskedToCheck() {
        XCTAssertEqual(summary(nil).title, "Checking…")
        let ready = AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: now)
        XCTAssertEqual(summary(ready, checking: true).level, .pending)
    }

    func testMissingCLIOffersInstallOnlyWhenTheMacCan() {
        let installable = AgentProviderHealth(provider: "claude", installed: false, checkedAt: now, canInstall: true)
        XCTAssertEqual(summary(installable).action, .install)
        let manual = AgentProviderHealth(provider: "claude", installed: false, checkedAt: now)
        XCTAssertEqual(summary(manual).action, .checkAgain)
        XCTAssertEqual(summary(manual).title, "Not installed")
    }

    func testRunningInstallShowsProgress() {
        let health = AgentProviderHealth(provider: "claude", installed: false, checkedAt: now, canInstall: true)
        let run = AgentProviderMaintenance(provider: "claude", action: .install, command: "npm i -g x",
                                           status: .running, startedAt: now)
        let result = summary(health, maintenance: run)
        XCTAssertEqual(result.title, "Installing…")
        XCTAssertNil(result.action)
    }

    func testFailedUpdateSaysWhy() {
        let health = AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: now)
        let run = AgentProviderMaintenance(provider: "claude", action: .update, command: "brew upgrade x",
                                           status: .failed, startedAt: now, message: "No network")
        let result = summary(health, maintenance: run)
        XCTAssertEqual(result.level, .blocked)
        XCTAssertEqual(result.detail, "No network")
        XCTAssertEqual(result.action, .checkAgain)
    }

    func testUnsupportedVersionNeedsAnUpdate() {
        let advisory = AgentProviderVersionAdvisory(status: .unsupported, latestVersion: "2.1", minimumVersion: "2.0",
                                                    canUpdate: true)
        let health = AgentProviderHealth(provider: "claude", installed: true, version: "1.9", auth: .signedIn,
                                         checkedAt: now, versionAdvisory: advisory)
        let result = summary(health)
        XCTAssertEqual(result.title, "Update needed")
        XCTAssertEqual(result.action, .update(latest: "2.1"))
        XCTAssertEqual(result.action?.title, "Update to 2.1")
    }

    func testSignedOutAsksToSignInOnTheMac() {
        let health = AgentProviderHealth(provider: "claude", installed: true, auth: .signedOut, checkedAt: now)
        let result = summary(health)
        XCTAssertEqual(result.title, "Needs sign-in")
        XCTAssertEqual(result.action, .checkAgain)
    }

    func testUpdateAvailableKeepsTheAccount() {
        let advisory = AgentProviderVersionAdvisory(status: .behindLatest, latestVersion: "3.0", canUpdate: true)
        let health = AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, email: "a@b.c",
                                         checkedAt: now, versionAdvisory: advisory)
        let result = summary(health)
        XCTAssertEqual(result.level, .attention)
        XCTAssertTrue(result.detail.hasPrefix("a@b.c"))
        XCTAssertEqual(result.action, .update(latest: "3.0"))
    }

    func testReadyNamesTheAccount() {
        let health = AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn,
                                         account: "Claude Max", email: "a@b.c", checkedAt: now)
        let result = summary(health)
        XCTAssertEqual(result.level, .ready)
        XCTAssertEqual(result.detail, "Signed in as a@b.c · Claude Max")
        XCTAssertNil(result.action)
    }
}
