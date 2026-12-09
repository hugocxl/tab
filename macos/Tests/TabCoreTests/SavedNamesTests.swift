import Foundation
import XCTest
@testable import TabCore

/// Folders were called projects before they were called repositories. Settings written
/// with the old names load, and `state.json` keeps the names it always had.
final class SavedNamesTests: XCTestCase {
    func testSettingsWithTheOldNamesLoad() throws {
        let id = "01000000-0000-4000-8000-000000000001"
        let json = """
        {"appearance":{"sidebarLayout":"projects","projectRecent":["\(id)"],"sidebarProjectOrder":"manual"},
         "projects":{"searchRoot":"~/code"},"openers":{"projectTarget":"com.example.editor"},
         "keymap":{"next_project":"ctrl-shift-]"}}
        """
        let settings = try Settings.decode(Data(json.utf8))
        XCTAssertEqual(settings.appearance.sidebarLayout, .repositories)
        XCTAssertEqual(settings.appearance.repositoryRecent.map { $0.description.lowercased() }, [id])
        XCTAssertEqual(settings.repositories.searchRoot, "~/code")
        XCTAssertEqual(settings.openers.repositoryTarget, "com.example.editor")
        XCTAssertEqual(settings.keymap.overrides["next_repository"], "ctrl-shift-]")
    }

    func testSavingASectionWritesTodaysNamesOverTheOldOnes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"appearance":{"sidebarLayout":"projects","projectRecent":[]}}"#.utf8).write(to: url)
        var appearance = try Appearance.load(url)
        XCTAssertEqual(appearance.sidebarLayout, .repositories)
        appearance.sidebarLayout = .tabs
        try appearance.save(to: url)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let section = saved?["appearance"] as? [String: Any]
        XCTAssertEqual(section?["sidebarLayout"] as? String, "tabs")
        XCTAssertNil(section?["projectRecent"])
        XCTAssertNotNil(section?["repositoryRecent"])
    }

    func testTheOldWorktreeLocationTokenStillNamesTheRepository() throws {
        let path = try TabConfig.worktreeDirectory(location: "/w/{project-name}/{branch}", repositoryName: "app",
                                                   repositoryDirectory: "/code/app", branch: "fix")
        XCTAssertEqual(path, "/w/app/fix")
    }

    func testStateKeepsItsSavedNamesAndReadsTheRenamedOnes() throws {
        let state = try AppState.bootstrap()
        let data = try AppStateStore.encode(state)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var window = try XCTUnwrap(saved["window"] as? [String: Any])
        XCTAssertNotNil(saved["projects"], "older versions read this name")
        XCTAssertNotNil(window["currentProject"], "older versions read this name")
        XCTAssertEqual(try AppStateStore.decode(data).repositories, state.repositories)

        // What versions 0.200 to 0.204 wrote.
        saved["repositories"] = saved.removeValue(forKey: "projects")
        window["currentRepository"] = window.removeValue(forKey: "currentProject")
        saved["window"] = window
        let renamed = try AppStateStore.decode(JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(renamed.repositories, state.repositories)
        XCTAssertEqual(renamed.window.currentRepository, state.window.currentRepository)
    }
}
