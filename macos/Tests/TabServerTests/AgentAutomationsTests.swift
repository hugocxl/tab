import Foundation
import TabProtocol
import XCTest
@testable import TabServer

final class AgentAutomationsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-auto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private var file: URL { folder.appendingPathComponent("automations.json") }

    private func automation(_ id: String, _ schedule: AgentSchedule) -> AgentAutomation {
        AgentAutomation(id: id, name: id, repository: RepositoryId(), prompt: "Triage new issues", provider: .claude, schedule: schedule)
    }

    func testAutomationsAreSavedListedWithTheirNextRunAndRunOnDemand() throws {
        let started = LockedBox<[String]>([])
        let store = AgentAutomations(url: file)
        store.start = { automation in
            started.set(started.get() + [automation.id])
            return SessionId()
        }
        defer { store.stop() }
        guard case .automations(let added) = try store.handle(.add(automation("triage", .init(frequency: .daily, hour: 9)))) else {
            return XCTFail()
        }
        XCTAssertNotNil(added.first?.nextRun)
        _ = try store.handle(.setEnabled(id: "triage", enabled: false))
        guard case .automations(let disabled) = try store.handle(.list) else { return XCTFail() }
        XCTAssertNil(disabled.first?.nextRun, "a disabled automation doesn't run")

        guard case .started(let session) = try store.handle(.run(id: "triage")) else { return XCTFail() }
        XCTAssertEqual(started.get(), ["triage"])
        let reloaded = AgentAutomations(url: file)
        defer { reloaded.stop() }
        guard case .automations(let saved) = try reloaded.handle(.list) else { return XCTFail() }
        XCTAssertEqual(saved.map(\.id), ["triage"])
        XCTAssertEqual(saved.first?.enabled, false)
        XCTAssertEqual(saved.first?.lastSession, session)

        _ = try reloaded.handle(.remove(id: "triage"))
        XCTAssertThrowsError(try reloaded.handle(.run(id: "triage")))
    }

    func testAnEnabledAutomationRunsWhenItsTimeComes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let nine = calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 9))!
        let base = nine.addingTimeInterval(-1), wall = Date()
        let store = AgentAutomations(url: file, calendar: calendar, now: { base.addingTimeInterval(Date().timeIntervalSince(wall)) })
        let ran = expectation(description: "ran at 09:00")
        store.start = { automation in
            XCTAssertEqual(automation.id, "standup")
            ran.fulfill()
            return SessionId()
        }
        defer { store.stop() }
        _ = try store.handle(.add(automation("standup", .init(frequency: .weekdays, hour: 9))))
        wait(for: [ran], timeout: 5)
    }
}
