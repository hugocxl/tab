import Foundation
import XCTest
@testable import TabProtocol

/// What a peer or agent sends can't reach past the checks: protected paths, grantable command
/// prefixes, screen frames, push topics and simulator steps.
final class HardeningTests: XCTestCase {
    func testAgentAndLoginConfigurationIsProtected() {
        let paths = AgentProtectedPaths.standard
        for path in ["/Users/me/.config/tab/settings.json", ".config/tab/settings.json", "/Users/me/.opencode/agent.md",
                     "/repo/.pi/settings.json", "/repo/.kiro/steering/x.md", "/repo/.agent/rules.md", "/repo/.grok/x.json",
                     "/Users/me/.gnupg/gpg.conf", "/Users/me/Library/LaunchAgents/evil.plist", "/Library/LaunchDaemons/x.plist",
                     "/repo/opencode.json", "/repo/sub/opencode.jsonc", "/Users/me/.config/fish/config.fish"] {
            XCTAssertTrue(paths.protects(path), path)
        }
        XCTAssertTrue(paths.protects("~/.config/tab/settings.json"))
        XCTAssertTrue(paths.named(inCommand: "echo x >> ~/.config/tab/settings.json"))
        XCTAssertTrue(paths.protects("/repo/.config/x", in: "/repo"))
        XCTAssertFalse(paths.protects("/repo/config/x.json", in: "/repo"))
        XCTAssertFalse(paths.protects("/Users/me/.config/repo/main.swift", in: "/Users/me/.config/repo"),
                       "a repository inside a protected folder isn't protected throughout")
    }

    func testRunPrefixesMustNameAScript() {
        for prefix in ["npm run --", "pnpm run --", "yarn run --", "npm run -- build", "npm run --silent"] {
            XCTAssertFalse(AgentApprovalGrant.isGrantablePrefix(prefix), prefix)
        }
        XCTAssertTrue(AgentApprovalGrant.isGrantablePrefix("npm run build"))
        XCTAssertTrue(AgentApprovalGrant.prefix("npm run build", covers: "npm run build -- --verbose"))
        XCTAssertFalse(AgentApprovalGrant.prefix("npm run --", covers: "npm run -- evil"))
    }

    func testGoPrefixesStayInsideTheRepository() {
        for command in ["go test ./...", "go test .", "go test -run TestX ./pkg/...", "go build ./cmd/tool", "go build main.go",
                        "go vet ./..."] {
            XCTAssertTrue(AgentApprovalGrant.prefix(command.hasPrefix("go test") ? "go test" : command.hasPrefix("go vet") ? "go vet" : "go build",
                                                    covers: command), command)
        }
        for command in ["go test /tmp/evil", "go test ../other/...", "go test ./../other", "go test ./a/../../b",
                        "go test github.com/evil/pkg", "go build /tmp/x.go", "go build ../x.go", "go test -- /tmp/evil",
                        "go build ~/x.go", "go vet /tmp/evil"] {
            let prefix = String(command.split(separator: " ").prefix(2).joined(separator: " "))
            XCTAssertFalse(AgentApprovalGrant.prefix(prefix, covers: command), command)
        }
        XCTAssertFalse(AgentApprovalGrant.isGrantablePrefix("go test /tmp/evil"))
    }

    func testScreenFramesStayOnTheirScreen() {
        func frame(_ rows: [Row]) -> ScreenFrame {
            ScreenFrame(size: Size(cols: 10, rows: 2), seq: 1, reset: true, rows: rows, cursor: Cursor(row: 0, col: 0),
                        modes: Modes(), historyRows: .max)
        }
        XCTAssertNoThrow(try frame([Row(index: 0, runs: []), Row(index: 1, runs: [])]).validate())
        XCTAssertThrowsError(try frame([Row(index: 2, runs: [])]).validate())
        XCTAssertThrowsError(try frame([Row(index: .max, runs: [])]).validate())
        XCTAssertThrowsError(try frame(Array(repeating: Row(index: 0, runs: []), count: 3)).validate())
    }

    func testPushTopicsAreBundleIdentifiers() {
        func push(_ topic: String) -> PushRegistration { PushRegistration(token: Data(count: 32), topic: topic, sandbox: false) }
        for topic in ["com.hugocxl.tab", "com.hugocxl.tab-dev.1a2b3c", "A1.b-2"] {
            XCTAssertNoThrow(try push(topic).validate(), topic)
        }
        for topic in ["", ".com.x", "com.x.", "com.x\r\nx-evil: 1", "com x", "com.x\t", "com/x", "com_x", "cóm.x",
                      String(repeating: "a", count: 257)] {
            XCTAssertThrowsError(try push(topic).validate(), topic)
        }
    }

    func testSimulatorsAreNamedByUDIDOrAVD() {
        func valid(_ ref: SimulatorRef) -> Bool { (try? RequestBody.simulatorScreenshot(ref).validate()) != nil }
        XCTAssertTrue(valid(.iOS("8B6C7A2E-1F3D-4C5B-9A8E-7D6C5B4A3F21")))
        for id in ["booted", "-h", "..", "X", "../x", "8B6C7A2E-1F3D-4C5B-9A8E-7D6C5B4A3F21 "] {
            XCTAssertFalse(valid(.iOS(id)), id)
        }
        for id in ["Pixel_8", "Pixel_8_API_35", "emulator-5554", "a.b"] {
            XCTAssertTrue(valid(.android(id)), id)
        }
        for id in ["", ".", "..", "-avd", "_x", "Pixel 8", "x/y", "x\n", String(repeating: "a", count: 257)] {
            XCTAssertFalse(valid(.android(id)), id)
        }
    }

    func testSimulatorStepsNameAppsPathsAndURLsPlainly() {
        func drive(_ steps: [SimulatorStep], logs: SimulatorLogOptions? = nil) -> Bool {
            let body = RequestBody.simulatorDrive(simulator: .android("Pixel_8"), drive: SimulatorDrive(steps: steps, logs: logs))
            return (try? body.validate()) != nil
        }
        XCTAssertTrue(drive([.launch(app: "com.example.app"), .terminate(app: "com.example_app"), .uninstall(app: "com.ex-ample"),
                             .install(path: "/tmp/A.app"), .install(path: "build/A.apk"), .openURL("myapp://x"),
                             .openURL("https://example.com/a?b=c")],
                            logs: SimulatorLogOptions(app: "com.example")))
        for step: SimulatorStep in [.launch(app: "-a"), .launch(app: ""), .launch(app: "com.x y"), .terminate(app: "../x"),
                                    .uninstall(app: "com/x"), .launch(app: "com.x\n"), .install(path: ""), .install(path: "-rf"),
                                    .install(path: "/tmp/a\nb"), .openURL(""), .openURL("-x"), .openURL("noscheme"),
                                    .openURL("file:///etc/passwd"), .openURL("FILE:///x"), .openURL("1x://y"), .openURL("a://b\r\nc"),
                                    .openURL(":x")] {
            XCTAssertFalse(drive([step]), "\(step)")
        }
        XCTAssertFalse(drive([], logs: SimulatorLogOptions(app: "-x")))
        XCTAssertFalse((try? RequestBody.simulatorAction(simulator: .android("Pixel_8"), action: .openURL("file:///x")).validate()) != nil)
        XCTAssertTrue((try? RequestBody.simulatorAction(simulator: .android("Pixel_8"), action: .openURL("myapp://x")).validate()) != nil)
    }
}
