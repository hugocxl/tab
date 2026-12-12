import XCTest
@testable import TabCore

/// What project agents are told: the coordinator's routing and tools, and a thread's place.
final class ProjectAgentContextTests: XCTestCase {
    private func text(_ info: AgentContext.Repository.ProjectInfo) -> String {
        AgentContext(place: .agentPane(agent: "a"), repository: AgentContext.Repository(
            name: "Beta", directory: "/p/beta", kind: .project(info))).text
    }

    private let linked = [AgentContext.Repository.Linked(name: "api", directory: "/src/api", note: "Backend",
                                                         baseBranch: "main")]

    func testADynamicCoordinatorRoutesByProfileAndKnowsTheProjectCommands() {
        let dynamic = text(.init(isCoordinator: true, threadAuto: true))
        XCTAssertTrue(dynamic.contains("pass `--profile fast|balanced|deep|review`"))
        XCTAssertTrue(dynamic.contains("--exclude-provider <id>"))
        XCTAssertFalse(dynamic.contains("always pass `--provider`, `--model` and `--effort`"),
                       "dynamic routing doesn't contradict itself")
        for command in ["tab project memory append", "tab project memory read", "tab project info", "tab project files",
                        "tab thread diff <id>", "tab thread send <id>", "--group-size <N>", "tab thread delete <id>"] {
            XCTAssertTrue(dynamic.contains(command), command)
        }

        let fixed = text(.init(isCoordinator: true, threadAuto: false))
        XCTAssertTrue(fixed.contains("Leave out the options to use the project's thread defaults"))
        XCTAssertTrue(fixed.contains("still override them per task"))
        XCTAssertFalse(fixed.contains("route threads dynamically"))
    }

    func testAThreadWithoutALaneKnowsTheLinkedRepositoriesFromItsFirstTurn() {
        let thread = text(.init(isCoordinator: false, repositories: linked, onlyLinkedRepositories: true))
        XCTAssertTrue(thread.contains("## Linked repositories"))
        XCTAssertTrue(thread.contains("api (`/src/api`), base branch `main`: Backend"))
        XCTAssertTrue(thread.contains("Threads work only in these repositories"))

        let inLane = text(.init(isCoordinator: false, repositories: linked, lanes: [
            .init(repository: "api", directory: "/wt/api-fix", branch: "fix", base: "main"),
        ]))
        XCTAssertFalse(inLane.contains("## Linked repositories"), "a lane's checkouts say where it works")
        XCTAssertTrue(inLane.contains("tab thread merge"), "a worktree lane commits and leaves merging to its parent")
    }

    func testAThreadWorkingInPlaceIsntToldToLeaveMergingToItsParent() {
        let inPlace = text(.init(isCoordinator: false, lanes: [
            .init(repository: "api", directory: "/src/api", branch: "main", base: "main"),
        ]))
        XCTAssertTrue(inPlace.contains("`/src/api`"))
        XCTAssertFalse(inPlace.contains("tab thread merge"))
        XCTAssertFalse(inPlace.contains("Commit your work on the lane's branch"))
    }
}
