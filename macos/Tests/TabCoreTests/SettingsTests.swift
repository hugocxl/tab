import XCTest
@testable import TabCore

final class SettingsTests: XCTestCase {
    // MARK: Compatibility

    func testDefaultsRoundTripAndAMissingFileIsCreatedOnce() throws {
        let directory = try TemporaryDirectory()
        let path = directory.file("settings.json")
        XCTAssertEqual(try Settings.load(path), Settings())
        let created = try directory.read("settings.json")
        XCTAssertEqual(try Settings.load(path), Settings())
        XCTAssertEqual(try directory.read("settings.json"), created)
        XCTAssertEqual(try roundTrip(Settings()), Settings())
    }

    func testUnknownKeysAndMissingKeysAreTolerated() throws {
        let directory = try TemporaryDirectory()
        let source = """
        {
          "future": {"anything": [1, 2]},
          "window": {"confirmRunningProcess": false, "newOption": "x"},
          "appearance": {"darkTheme": "Dracula", "layout": "tab_focused", "tipsVisible": true,
                         "agentsPanelDock": "right", "agentSessionsProviders": ["claude"]},
          "browser": {"searchEngine": "duckDuckGo"},
          "keymap": {"split_right": "cmd-alt-d"}
        }
        """
        let path = try directory.write("settings.json", source)
        let settings = try Settings.load(path)
        XCTAssertFalse(settings.window.confirmRunningProcess)
        XCTAssertEqual(settings.appearance.darkTheme, "Dracula")
        XCTAssertEqual(settings.appearance.lightTheme, "Tab Light")
        XCTAssertEqual(settings.browser.searchEngine, .duckDuckGo)
        XCTAssertTrue(settings.browser.enabled)
        XCTAssertEqual(settings.keymap.chord(.splitRight)?.rawValue, "cmd-alt-d")
        XCTAssertEqual(try directory.read("settings.json"), source)
        XCTAssertEqual(try Settings.decode(Data("  \n".utf8)), Settings())
    }

    func testValuesOfTheWrongTypeAreErrorsNamingTheSetting() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"window": {"confirmRunningProcess": "no"}}"#)
        XCTAssertThrowsError(try Settings.load(path)) { error in
            XCTAssertTrue("\(error)".contains("confirmRunningProcess"), "\(error)")
        }
    }

    func testSectionSavesKeepOtherSectionsAndUnknownKeys() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"window": {"confirmRunningProcess": false}, "custom": {"keep": true}}"#)
        var settings = try Settings.load(path)
        settings.browser.openTerminalLinks = true
        try settings.saveBrowser(to: path)
        try settings.setRepositorySearchRoot("/code", in: path)
        let loaded = try Settings.load(path)
        XCTAssertEqual(loaded, settings)
        XCTAssertFalse(loaded.window.confirmRunningProcess)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        XCTAssertEqual((object["custom"] as? [String: Bool])?["keep"], true)
        var invalid = settings
        invalid.browser.homePage = "not a page"
        XCTAssertThrowsError(try invalid.saveBrowser(to: path))
        XCTAssertEqual(try Settings.load(path), loaded)
    }

    func testSavingCloseConfirmationPreservesInvalidFilesAndInMemoryPreferences() throws {
        let directory = try TemporaryDirectory()
        for source in ["not valid JSON", #"{"window": "invalid"}"#] {
            let path = try directory.write("settings.json", source)
            var settings = Settings()
            XCTAssertThrowsError(try settings.setConfirmRunningProcess(false, in: path))
            XCTAssertTrue(settings.window.confirmRunningProcess)
            XCTAssertEqual(try directory.read("settings.json"), source)
        }
        let blocked = try directory.write("blocked", "keep this file")
        var settings = Settings()
        XCTAssertThrowsError(try settings.setConfirmRunningProcess(false, in: blocked.appendingPathComponent("settings.json")))
        XCTAssertTrue(settings.window.confirmRunningProcess)
        XCTAssertEqual(try directory.read("blocked"), "keep this file")
    }

    // MARK: Appearance

    func testAppearanceSavesOnlyChangesAndKeepsOtherWindowsChanges() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"appearance": {"sidebarRepositoryOrder": "name"}, "window": {"confirmRunningProcess": false}}"#)
        var appearance = try Appearance.load(path)
        XCTAssertEqual(appearance.sidebarRepositoryOrder, .name)
        for order in RepositoryOrder.allCases {
            let previous = appearance
            appearance.sidebarRepositoryOrder = order
            appearance = try appearance.saveChanges(since: previous, to: path)
            let saved = try Settings.load(path)
            XCTAssertEqual(saved.appearance, appearance)
            XCTAssertFalse(saved.window.confirmRunningProcess)
        }

        let initial = try Appearance.load(path)
        var one = initial
        one.sidebarExpanded = !initial.sidebarExpanded
        try one.saveChanges(since: initial, to: path)
        var two = initial
        two.sidePanel = .files
        let saved = try two.saveChanges(since: initial, to: path)
        XCTAssertEqual(saved.sidebarExpanded, one.sidebarExpanded, "another window's change is kept")
        XCTAssertEqual(saved.sidePanel, .files)
        XCTAssertEqual(try Appearance.load(path), saved)
    }

    func testSourceControlViewPreferenceSurvivesEncodingAndOlderSettings() throws {
        var appearance = try JSONDecoder().decode(Appearance.self, from: Data("{}".utf8))
        appearance.sourceControlTree = true
        let restored = try JSONDecoder().decode(Appearance.self, from: JSONEncoder().encode(appearance))
        XCTAssertTrue(restored.sourceControlTree)
    }

    func testSidebarHostRoundTripsAndMatchesServers() throws {
        let first = ServerId()
        let second = ServerId()
        for (host, expected) in [(SidebarHost.all, [true, true, true]), (.local, [true, false, false]), (.server(first), [false, true, false])] {
            XCTAssertEqual([ServerId.local, first, second].map(host.matches), expected)
            var appearance = Appearance()
            appearance.sidebarHost = host
            XCTAssertEqual(try roundTrip(appearance).sidebarHost, host)
        }
    }

    // MARK: Servers

    private func names(_ settings: Settings) -> [String] { settings.servers.map(\.name) }

    func testServersLoadAndSavesKeepOtherSettingsAndHandEdits() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"window": {"confirmRunningProcess": false}, "servers": [{"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "name": "box", "ssh": "dev@box"}]}"#)
        var settings = try Settings.load(path)
        let first = try XCTUnwrap(ServerId("6f9619ff8b86d011b42d00c04fc964ff"))
        XCTAssertEqual(settings.servers, [ServerEntry(id: first, name: "box", ssh: "dev@box")])
        XCTAssertEqual(settings.server(first)?.ssh, "dev@box")

        let build = ServerEntry(name: "build", ssh: "ci@build.example.com")
        try settings.addServer(build, in: path)
        let hand = ServerEntry(name: "hand", ssh: "hand@host")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var servers = try XCTUnwrap(object["servers"] as? [[String: Any]])
        servers.append(["id": hand.id.description, "name": "hand", "ssh": "hand@host"])
        object["servers"] = servers
        try JSONSerialization.data(withJSONObject: object).write(to: path)

        var changed = build
        changed.name = "builder"
        changed.identityFile = "~/.ssh/build key"
        changed.passwordLogin = true
        changed.port = 2222
        try settings.updateServer(changed, in: path)
        XCTAssertEqual(names(settings), ["box", "builder", "hand"])
        let loaded = try Settings.load(path)
        XCTAssertEqual(loaded.servers, settings.servers)
        XCTAssertFalse(loaded.window.confirmRunningProcess)

        try settings.removeServers([first], in: path)
        XCTAssertEqual(names(settings), ["builder", "hand"])
        try settings.removeServers([build.id, hand.id], in: path)
        XCTAssertTrue(settings.servers.isEmpty)
        XCTAssertFalse(try directory.read("settings.json").contains("servers"))
        XCTAssertFalse(try Settings.load(path).window.confirmRunningProcess)
    }

    func testServersArePlacedAndRegroupedInOneWriteInListedOrder() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"window": {"confirmRunningProcess": false}}"#)
        var settings = try Settings.load(path)
        let a = ServerEntry(name: "a", ssh: "dev@a")
        let b = ServerEntry(name: "b", ssh: "dev@b", group: "Build")
        let c = ServerEntry(name: "c", ssh: "dev@c", group: "Build")
        let d = ServerEntry(name: "d", ssh: "dev@d", group: "Deploy")
        for entry in [a, b, c, d] { try settings.addServer(entry, in: path) }
        func listed() -> [String] { settings.servers.map { "\($0.name):\($0.group ?? "-")" } }
        try settings.placeServers([d.id], group: "Build", before: c.id, in: path)
        XCTAssertEqual(listed(), ["a:-", "b:Build", "d:Build", "c:Build"])
        try settings.placeServers([a.id, b.id], group: "Deploy", before: nil, in: path)
        XCTAssertEqual(listed(), ["d:Build", "c:Build", "a:Deploy", "b:Deploy"])
        XCTAssertEqual(settings.serverGroups, ["Build", "Deploy"])
        try settings.setServersGroup([c.id, ServerId()], group: nil, in: path)
        XCTAssertEqual(try Settings.load(path).servers, settings.servers)
        let before = try directory.read("settings.json")
        for invalid in ["", " ", "Prod\u{7}", String(repeating: "g", count: 257)] {
            XCTAssertThrowsError(try settings.setServersGroup([a.id], group: invalid, in: path), invalid)
            XCTAssertEqual(try directory.read("settings.json"), before)
        }
    }

    func testCustomCommandsRejectAmbiguousLoginsAndInvalidServersChangeNothing() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"window": {"confirmRunningProcess": false}}"#)
        var settings = try Settings.load(path)
        let custom = ServerEntry(name: "VM", ssh: "", sshCommand: "'/Applications/VM Tool/vm' ssh 'dev box' --")
        try settings.addServer(custom, in: path)
        XCTAssertEqual(try Settings.load(path).servers, settings.servers)
        let source = try directory.read("settings.json")
        var invalid: [ServerEntry] = []
        for change in [
            { (entry: inout ServerEntry) in entry.ssh = "box" },
            { $0.identityFile = "key" },
            { $0.passwordLogin = true },
            { $0.port = 22 },
            { $0.sshCommand = "vm 'unterminated" },
            { $0.sshCommand = "" },
            { $0.name = " " },
        ] {
            var entry = custom
            change(&entry)
            invalid.append(entry)
        }
        for entry in invalid {
            XCTAssertThrowsError(try settings.updateServer(entry, in: path))
            XCTAssertEqual(try directory.read("settings.json"), source)
        }
        XCTAssertThrowsError(try settings.addServer(ServerEntry(id: .local, name: "This Mac", ssh: "me@localhost"), in: path))
        XCTAssertThrowsError(try settings.updateServer(ServerEntry(name: "box", ssh: "dev@box"), in: path))
        XCTAssertThrowsError(try settings.addServer(ServerEntry(name: "box", ssh: "dev@box", port: 70000), in: path))
        XCTAssertEqual(try directory.read("settings.json"), source)

        let other = ServerId().description
        for servers in [
            #"[{"id": "\#(ServerId.local)", "name": "This Mac", "ssh": "me@localhost"}]"#,
            #"[{"id": "\#(other)", "name": "a", "ssh": "a@host"}, {"id": "\#(other)", "name": "b", "ssh": "b@host"}]"#,
            #"[{"id": "\#(other)", "name": "box", "ssh": " "}]"#,
            #"[{"id": "box", "name": "box", "ssh": "dev@box"}]"#,
        ] {
            let source = #"{"servers": \#(servers)}"#
            try directory.write("settings.json", source)
            XCTAssertThrowsError(try Settings.load(path), servers)
            XCTAssertEqual(try directory.read("settings.json"), source)
        }
    }

    // MARK: Browser

    func testBrowserSettingsResolveInputAndCheckTheHomePage() throws {
        XCTAssertNil(BrowserSettings().homeURL)
        let directory = try TemporaryDirectory()
        let path = try directory.write("settings.json", #"{"browser": {"searchEngine": "duckDuckGo", "homePage": "example.com"}}"#)
        let settings = try Settings.load(path)
        XCTAssertEqual(settings.browser.homeURL, "https://example.com")
        XCTAssertEqual(settings.browser.resolve("a b"), "https://duckduckgo.com/?q=a+b")
        func resolve(_ input: String) -> String? { BrowserAddress.resolveInput(input, engine: .google) }
        XCTAssertEqual(resolve("https://example.com/a?b=c"), "https://example.com/a?b=c")
        XCTAssertEqual(resolve("example.com/docs"), "https://example.com/docs")
        XCTAssertEqual(resolve("localhost:3000/app"), "http://localhost:3000/app")
        XCTAssertEqual(resolve("127.0.0.1:8080"), "http://127.0.0.1:8080")
        XCTAssertEqual(resolve("192.168.1.2"), "http://192.168.1.2")
        XCTAssertEqual(resolve("about:blank"), "about:blank")
        XCTAssertEqual(resolve("rust lifetimes"), "https://www.google.com/search?q=rust+lifetimes")
        XCTAssertNil(resolve("   "))
        for unsafe in ["javascript:alert(1)", "data:text/html,hi", "file:///etc/passwd"] {
            XCTAssertTrue(resolve(unsafe)?.hasPrefix("https://www.google.com/search?q=") ?? false, unsafe)
        }
        XCTAssertEqual(SearchEngine.duckDuckGo.searchURL("a&b=c ü"), "https://duckduckgo.com/?q=a%26b%3Dc+%C3%BC")
        XCTAssertTrue(BrowserAddress.engineLoads("blob:https://example.com/1"))
        XCTAssertFalse(BrowserAddress.engineLoads("mailto:me@example.com"))
        XCTAssertEqual(BrowserAddress.displayTitle("", url: "https://user@docs.rs:443/x"), "docs.rs")
        XCTAssertNil(BrowserAddress.displayTitle("", url: BrowserAddress.blank))
        XCTAssertEqual(BrowserAddress.zoomIn(2.9), BrowserAddress.maximumZoom)
    }

    // MARK: Proxy

    private func proxy() -> ProxySettings { ProxySettings(host: "proxy.local", port: 8080) }

    func testProxyURLsEscapeCredentialsAndBracketIPv6Hosts() {
        XCTAssertEqual(proxy().url, "http://proxy.local:8080")
        let socks = ProxySettings(kind: .socks5, host: "::1", port: 1080, username: "me@work", password: "p:ss/word")
        XCTAssertEqual(socks.url, "socks5://me%40work:p%3Ass%2Fword@[::1]:1080")
        XCTAssertEqual(socks.urlWithRemoteNames, "socks5h://me%40work:p%3Ass%2Fword@[::1]:1080")
        var userOnly = proxy()
        userOnly.username = "me"
        XCTAssertEqual(userOnly.url, "http://me@proxy.local:8080")
        var withBypass = proxy()
        withBypass.bypass = "localhost, 127.0.0.1  .internal"
        let environment = withBypass.environment
        for name in ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"] {
            XCTAssertEqual(environment[name], "http://proxy.local:8080")
        }
        XCTAssertEqual(environment["no_proxy"], "localhost,127.0.0.1,.internal")
        XCTAssertEqual(proxy().environment["NO_PROXY"], "")
    }

    func testBypassedHostsMatchAsNoProxyDoes() {
        var bypass = proxy()
        bypass.bypass = "localhost, 127.0.0.1 ::1 .internal example.com"
        for host in ["localhost", "127.0.0.1", "::1", "[::1]", "box.internal", "internal", "example.com", "git.EXAMPLE.com"] {
            XCTAssertTrue(bypass.bypasses(host), host)
        }
        for host in ["box.example", "notexample.com", "127.0.0.2", "internal.box"] {
            XCTAssertFalse(bypass.bypasses(host), host)
        }
        for (entry, host, expected) in [
            ("10.20.30.0/24", "10.20.30.255", true), ("10.20.30.100/24", "10.20.30.1", true),
            ("10.20.30.0/24", "10.20.31.0", false), ("10.20.30.0/32", "10.20.30.1", false),
            ("0.0.0.0/0", "192.0.2.1", true), ("0.0.0.0/0", "::1", false),
            ("2001:db8::/33", "2001:db8:7fff::1", true), ("2001:db8::/33", "2001:db8:8000::1", false),
            ("2001:db8::1/128", "[2001:db8::1]", true), ("::/0", "127.0.0.1", false),
            ("127.0.0.0/8", "localhost", false), ("127.0.0.1/33", "127.0.0.1", false),
            ("::1/129", "::1", false), ("::1/-1", "::1", false), ("invalid/8", "127.0.0.1", false),
            ("*", "anything", true),
        ] {
            var settings = proxy()
            settings.bypass = entry
            XCTAssertEqual(settings.bypasses(host), expected, "\(entry): \(host)")
        }
        XCTAssertFalse(proxy().bypasses("localhost"))
    }

    func testInvalidProxiesAreRefusedAndTheFileIsPrivate() throws {
        for change in [
            { (proxy: inout ProxySettings) in proxy.host = "" },
            { $0.host = "http://proxy" },
            { $0.host = " proxy" },
            { $0.port = 0 },
            { $0.host = "proxy.local:3128" },
            { $0.password = "secret" },
            { $0.username = "me\n" },
        ] {
            var invalid = proxy()
            change(&invalid)
            XCTAssertThrowsError(try invalid.validate(), "\(invalid)")
        }
        var ipv6 = proxy()
        ipv6.host = "fe80::1"
        XCTAssertNoThrow(try ipv6.validate())

        let directory = try TemporaryDirectory()
        let path = directory.file("proxy.json")
        XCTAssertNil(try ProxySettings.load(path))
        var saved = proxy()
        saved.username = "me"
        saved.password = "secret"
        saved.global = true
        try saved.save(to: path)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o777, 0o600)
        XCTAssertEqual(try ProxySettings.load(path), saved)
        try ProxySettings.remove(path)
        try ProxySettings.remove(path)
        XCTAssertNil(try ProxySettings.load(path))
        for source in [#"{"username": "me", "password": "FAKE_SECRET" extra}"#, #"{"port": "FAKE_SECRET"}"#] {
            try directory.write("proxy.json", source)
            XCTAssertThrowsError(try ProxySettings.load(path)) { error in
                XCTAssertFalse("\(error)".contains("FAKE_SECRET"))
                XCTAssertTrue("\(error)".contains("invalid proxy settings"))
                XCTAssertTrue("\(error)".contains("proxy.json"))
            }
        }
    }

    // MARK: Terminal

    func testTerminalSettingsRoundTripAndAMissingFileGetsDefaults() throws {
        let directory = try TemporaryDirectory()
        let path = directory.file("terminal.json")
        XCTAssertEqual(try TerminalSettings.load(path), TerminalSettings())
        var settings = TerminalSettings()
        settings.fontFamily = "JetBrains Mono"
        settings.fontStyle = "Medium"
        settings.fallbackFonts = ["Symbols Nerd Font"]
        settings.characterSpacing = .percent(12.5)
        settings.lineHeight = 20
        settings.ligatures = false
        settings.cursorStyle = .outline
        settings.cursorBlink = .fast
        settings.optionKey = .leftAlt
        settings.selectionBackground = .text
        settings.appLinks = .never
        try settings.save(to: path)
        XCTAssertEqual(try TerminalSettings.load(path), settings)
        let text = try directory.read("terminal.json")
        XCTAssertTrue(text.contains("12.5%"), text)
        XCTAssertEqual(settings.fontFamilies, ["JetBrains Mono", "Symbols Nerd Font"])
    }

    func testTerminalFilesTolerateUnknownKeysAndRejectInvalidValues() throws {
        let loaded = try TerminalSettings.decode(Data(#"{"fontSize": 15, "future": 1, "options": {"cursorStyle": "bar"}}"#.utf8))
        XCTAssertEqual(loaded.fontSize, 15)
        XCTAssertEqual(loaded.cursorStyle, .block)
        XCTAssertEqual(loaded.fontFamily, TerminalSettings.defaultFontFamily)
        XCTAssertEqual(loaded.optionKey, .automatic)
        for invalid in [
            #"{"fontSize": 0}"#,
            #"{"fontFamily": ""}"#,
            #"{"lineHeight": 500}"#,
            #"{"characterSpacing": "40"}"#,
            #"{"cursorStyle": "triangle"}"#,
            #"{"optionKey": "both"}"#,
        ] {
            XCTAssertThrowsError(try TerminalSettings.decode(Data(invalid.utf8)), invalid)
        }
    }

    func testCorruptedFilesArePreservedAndInvalidSettingsNeverSave() throws {
        let directory = try TemporaryDirectory()
        let path = directory.file("terminal.json")
        var settings = try TerminalSettings.load(path)
        let saved = try directory.read("terminal.json")
        var invalid = settings
        invalid.fontSize = 100
        XCTAssertThrowsError(try invalid.save(to: path))
        XCTAssertEqual(try directory.read("terminal.json"), saved)

        settings.fontSize = 16
        try directory.write("terminal.json", "{ hand edit gone wrong")
        XCTAssertThrowsError(try settings.save(to: path))
        XCTAssertEqual(try directory.read("terminal.json"), "{ hand edit gone wrong")
        XCTAssertThrowsError(try TerminalSettings.load(path))
        try directory.write("terminal.json", saved)
        try settings.save(to: path)
        XCTAssertEqual(try TerminalSettings.load(path), settings)
    }

    func testCellAdjustmentsApplyInWholePixels() throws {
        XCTAssertEqual(try CellAdjustment("0"), .natural)
        XCTAssertEqual(try CellAdjustment("-2"), .pixels(-2))
        XCTAssertEqual(try CellAdjustment("10%"), .percent(10))
        XCTAssertFalse(try CellAdjustment("-100%").isValid)
        XCTAssertFalse(try CellAdjustment("50").isValid)
        XCTAssertEqual(CellAdjustment.natural.apply(natural: 15.3, scale: 2), 15.5)
        XCTAssertEqual(CellAdjustment.pixels(2).apply(natural: 15.3, scale: 2), 16.5)
        XCTAssertEqual(CellAdjustment.percent(10).apply(natural: 10, scale: 2), 11)
        XCTAssertEqual(CellAdjustment.pixels(-100).apply(natural: 10, scale: 2), 0.5)
    }

    func testOptionKeySendsAltByLayoutAndSide() {
        XCTAssertTrue(OptionKey.automatic.sendsAlt(left: true, right: false, usLayout: true))
        XCTAssertFalse(OptionKey.automatic.sendsAlt(left: true, right: false, usLayout: false))
        XCTAssertTrue(OptionKey.alt.sendsAlt(left: false, right: true, usLayout: false))
        XCTAssertFalse(OptionKey.characters.sendsAlt(left: true, right: true, usLayout: true))
        XCTAssertTrue(OptionKey.leftAlt.sendsAlt(left: true, right: false, usLayout: false))
        XCTAssertFalse(OptionKey.leftAlt.sendsAlt(left: false, right: true, usLayout: true))
    }

    func testStartupCommandsSplitAndJoinWithQuotes() throws {
        let arguments = ["/opt/homebrew/bin/fish", "--init-command", "set x 'a b'"]
        XCTAssertEqual(try Executable.commandArguments(Executable.commandLine(arguments)), arguments)
        XCTAssertEqual(try Executable.commandArguments(#"tmux new -A -s "my session""#), ["tmux", "new", "-A", "-s", "my session"])
        XCTAssertThrowsError(try Executable.commandArguments(#"zsh "unclosed"#))
    }

    func testServerEntryKindDefaultsToTabAndBuildsSSHCommand() throws {
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","name":"Mini M2","ssh":"mac-mini-m2"}"#
        let legacy = try JSONDecoder().decode(ServerEntry.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.kind, .tab)
        XCTAssertTrue(legacy.isTabServer)
        XCTAssertEqual(legacy.interactiveSSHCommand, "ssh -- mac-mini-m2")

        let sshEntry = ServerEntry(
            name: "Mini i5", kind: .ssh, ssh: "mac-mini-i5",
            identityFile: "/Users/me/my keys/id_ed25519", port: 2222
        )
        let decoded = try JSONDecoder().decode(ServerEntry.self, from: JSONEncoder().encode(sshEntry))
        XCTAssertEqual(decoded.kind, .ssh)
        XCTAssertFalse(decoded.isTabServer)
        XCTAssertEqual(decoded.interactiveSSHCommand, "ssh -p 2222 -i '/Users/me/my keys/id_ed25519' -- mac-mini-i5")

        let custom = ServerEntry(name: "VM", kind: .ssh, ssh: "", sshCommand: "vm ssh devbox")
        XCTAssertEqual(custom.interactiveSSHCommand, "vm ssh devbox")
    }

    func testServerEntriesRefuseDestinationsSSHOrAShellCouldMisread() {
        for accepted in ["mac-mini-m2", "dev@10.0.0.4", "ssh://dev@box.example.com:2222", "dev@[fe80::1]", "box_1"] {
            XCTAssertNoThrow(try ServerEntry(name: "Box", ssh: accepted).validate(), accepted)
        }
        for refused in ["", " ", "-oProxyCommand=open -a Calculator", "-J evil", "box;id", "box id", "$(id)", "`id`",
                        "box|id", "box&", "box'", "box\"", "box\\", "box\u{7}", "box\n", "~/box", "box*", "box?", "box!",
                        "box<", "box>", "box(", "box)"] {
            XCTAssertThrowsError(try ServerEntry(name: "Box", ssh: refused).validate(), refused.debugDescription)
        }
        // Even if a destination slipped past validation, `--` keeps ssh from reading it as an option.
        XCTAssertTrue(ServerEntry(name: "Box", ssh: "-oProxyCommand=x").interactiveSSHCommand.contains(" -- "))
    }

    private var homeLab: Infrastructure {
        Infrastructure(computers: [
            .init(id: "seat", name: "MacBook Air", role: .seat,
                  machine: MachineInfo(name: "MacBook Air", chip: "Apple M2", architecture: "arm64")),
            .init(id: "pro", name: "Mac Mini M2 Pro", role: .tabServer, ssh: "ssh mac-mini-m2-pro",
                  address: "alex@build-mac.example",
                  machine: MachineInfo(name: "Mac Mini M2 Pro", chip: "Apple M2 Pro", architecture: "arm64", cores: 12,
                                       memoryBytes: 32 * 1_073_741_824)),
            .init(id: "i5", name: "Mac Mini i5", role: .sshHost, ssh: "ssh mac-mini-i5",
                  address: "alex@lab-mac.example", group: "Lab"),
        ])
    }

    func testAgentContextNamesComputersOnlyWhenThereAreSeveral() {
        XCTAssertFalse(AgentContext(place: .agentPane(agent: "a1")).text.contains("computers"))
        // Agent panes learn where to find other providers; terminals' agents can't start Tab agents.
        XCTAssertTrue(AgentContext(place: .agentPane(agent: "a1")).text.contains("tab agent providers"))
        XCTAssertFalse(AgentContext(place: .terminal(session: "s1", name: nil)).text.contains("tab agent providers"))
        let alone = Infrastructure(computers: [.init(id: "seat", name: "MacBook Air", role: .seat)], receiver: "seat")
        XCTAssertFalse(AgentContext(place: .agentPane(agent: "a1"), infrastructure: alone).text.contains("computers"))
    }

    func testAgentContextOnTheSeatUsesItsSSHAliases() {
        let text = AgentContext(place: .agentPane(agent: "a1"), infrastructure: homeLab.received(by: "seat")).text
        XCTAssertTrue(text.contains("## The user's computers"))
        XCTAssertTrue(text.contains("You run on **MacBook Air**"))
        XCTAssertTrue(text.contains("the Mac the user sits at"))
        XCTAssertTrue(text.contains("- **MacBook Air** (you): where the user sits"))
        XCTAssertTrue(text.contains("- **Mac Mini M2 Pro**: Tab server, `ssh mac-mini-m2-pro` (alex@build-mac.example)"))
        XCTAssertTrue(text.contains("Apple M2 Pro, arm64, 12 cores, 32 GB"))
        XCTAssertTrue(text.contains("- **Mac Mini i5**: SSH only, no Tab, `ssh mac-mini-i5`"))
        XCTAssertTrue(text.contains("tab --host DEST session new"))
    }

    func testAgentContextOnAServerSaysTheUserIsElsewhereAndUsesAddresses() {
        let text = AgentContext(place: .terminal(session: "s1", name: nil), infrastructure: homeLab.received(by: "pro"),
                                machine: MachineInfo(name: "mini", chip: "Apple M2 Pro", architecture: "arm64")).text
        XCTAssertTrue(text.contains("You run on **Mac Mini M2 Pro** (Apple M2 Pro, arm64), a Tab server."))
        XCTAssertTrue(text.contains("The user sits at **MacBook Air**"))
        XCTAssertTrue(text.contains("cannot see this Mac's display"))
        XCTAssertTrue(text.contains("tab pane new browser http://localhost:<port>"))
        XCTAssertTrue(text.contains("- **Mac Mini M2 Pro** (you): Tab server"))
        XCTAssertTrue(text.contains("- **Mac Mini i5**: SSH only, no Tab, `ssh alex@lab-mac.example`, group Lab"))
        XCTAssertFalse(text.contains("`ssh mac-mini-i5`"), "the seat's aliases may not exist here")
    }

    func testAgentContextLiveViewerOverridesInfrastructureAndGuidesMobile() {
        // Explicit `.local` viewer overrides stale remote infrastructure.
        let backLocal = AgentContext(place: .agentPane(agent: "a1"),
                                     infrastructure: homeLab.received(by: "pro"),
                                     machine: MachineInfo(name: "Mac Mini M2 Pro"),
                                     viewer: .local).text
        XCTAssertTrue(backLocal.contains("the Mac the user sits at"))
        XCTAssertFalse(backLocal.contains("cannot see this Mac's display"))

        // Explicit `.mobile` viewer guides mobile display even without multi-computer infrastructure.
        let mobile = AgentContext(place: .agentPane(agent: "a1"),
                                  infrastructure: nil,
                                  machine: MachineInfo(name: "Mac Mini M2 Pro"),
                                  viewer: .mobile(name: "Hugo’s iPhone")).text
        XCTAssertTrue(mobile.contains("Hugo’s iPhone"))
        XCTAssertTrue(mobile.contains("0.0.0.0"))
        XCTAssertTrue(mobile.contains("tab pane new simulator"))

        let toRemote = AgentContext.viewerDelta(to: .remoteMac(name: "MacBook Air"), here: "Mac Mini M2 Pro")
        XCTAssertTrue(toRemote.contains("MacBook Air"))
        XCTAssertTrue(toRemote.contains("tab pane new browser"))
        let toMobile = AgentContext.viewerDelta(to: .mobile(name: "Hugo’s iPhone"), here: "Mac Mini M2 Pro")
        XCTAssertTrue(toMobile.contains("Hugo’s iPhone"))
        XCTAssertTrue(toMobile.contains("0.0.0.0"))
        let toLocal = AgentContext.viewerDelta(to: .local, here: "Mac Mini M2 Pro")
        XCTAssertTrue(toLocal.contains("Mac Mini M2 Pro"))
    }

    func testInfrastructureKeepsRolesFromNewerApps() throws {
        let json = #"{"computers":[{"id":"x","name":"Box","role":"linuxBox","future":1}],"receiver":"x"}"#
        let decoded = try JSONDecoder().decode(Infrastructure.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.computers.first?.role, .unknown("linuxBox"))
        XCTAssertEqual(try JSONDecoder().decode(Infrastructure.self, from: JSONEncoder().encode(decoded)), decoded)
    }
}
