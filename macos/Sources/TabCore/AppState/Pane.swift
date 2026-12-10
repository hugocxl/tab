import Foundation

// Tabs, panes and their contents are protocol types: each server keeps its
// tabs. These are the app's additions.

extension PaneContent {
    /// A repository-relative path with `/` separators, refusing paths that
    /// leave the repository.
    public static func relativePath(_ path: String) throws -> String {
        var path = Substring(path)
        while path.hasPrefix("./") { path = path.dropFirst(2) }
        while path.hasSuffix("/") { path = path.dropLast() }
        if path.isEmpty || path.hasPrefix("/") || path.split(separator: "/").contains("..") {
            throw AppError.invalidState("pane path must be relative to the repository")
        }
        return String(path)
    }
}

extension Pane {
    static func terminal(title: String = "Terminal", launch: TerminalLaunch? = nil) -> Pane {
        Pane(title: title, content: .terminal(session: nil), launch: launch)
    }
}

extension Tab {
    /// Keeps titles to what a title bar can show.
    mutating func sanitizeTitles() {
        for index in panes.indices {
            if case .agent = panes[index].content { panes[index].title = "Agent" }
        }
        var terminal = false
        for index in panes.indices where panes[index].content.isTerminal {
            panes[index].title = TerminalTitle.sanitizeOrDefault(panes[index].title)
            terminal = true
        }
        customTitle = customTitle.map {
            terminal ? TerminalTitle.sanitize($0) : $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// A tab as a restored backup puts it in `state.json`, with this app's titles
/// and zoom.
struct SavedTab: Decodable {
    let tab: Tab

    private enum Keys: String, CodingKey {
        case id, customTitle, color, pinned, panes, layout, zoomed, createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let saved = try container.decode([SavedPane].self, forKey: .panes)
        var tab = Tab(id: try container.decode(TabId.self, forKey: .id),
                      panes: saved.map(\.pane), layout: try container.decode(Layout<PaneId>.self, forKey: .layout))
        tab.customTitle = try container.decodeIfPresent(String.self, forKey: .customTitle)
        tab.color = try container.decodeIfPresent(TabColor.self, forKey: .color)
        tab.pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        tab.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        tab.zoomed = try container.decodeIfPresent(PaneId.self, forKey: .zoomed)
        tab.sanitizeTitles()
        do {
            try tab.validate()
        } catch {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(error)"))
        }
        self.tab = tab
    }
}

/// A saved pane with its title.
private struct SavedPane: Decodable {
    let pane: Pane

    private enum Keys: String, CodingKey { case title }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        var pane = try Pane(from: decoder)
        if let title = try container.decodeIfPresent(String.self, forKey: .title) { pane.title = title }
        self.pane = pane
    }
}
