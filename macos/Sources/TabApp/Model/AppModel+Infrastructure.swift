import Foundation
import TabClient
import TabCore

extension AppModel {
    /// The user's computers as this app sees them: this Mac, where the user
    /// sits, then every remote server in Settings.
    var infrastructure: Infrastructure {
        let seat = Infrastructure.Computer(id: ServerId.local.description, name: Self.thisMac.name, role: .seat,
                                           machine: Self.thisMac)
        let servers = settings.servers.map { entry in
            Infrastructure.Computer(
                id: entry.id.description, name: entry.name, role: entry.isTabServer ? .tabServer : .sshHost,
                ssh: entry.sshCommand == nil ? entry.interactiveSSHCommand : nil,
                sshCommand: entry.sshCommand, address: resolvedAddresses[entry.ssh], group: entry.group,
                machine: serverMachines[entry.id])
        }
        return Infrastructure(computers: [seat] + servers)
    }

    private static let thisMac = MachineInfo.current()

    /// This Mac and every configured remote host with live connection state,
    /// for `tab host list`.
    func hostList() -> JSONValue {
        var rows: [JSONValue] = [
            HostResolver.record(
                id: ServerId.local.description,
                name: Self.thisMac.name,
                kind: "local",
                host: "local",
                ssh: nil,
                address: nil,
                group: nil,
                state: connectionStateLabel(.local),
                isSelf: true,
                machine: Self.thisMac
            ),
        ]
        for entry in settings.servers {
            let resolved = resolvedAddresses[entry.ssh].flatMap { $0.isEmpty ? nil : $0 }
            rows.append(HostResolver.record(
                id: entry.id.description,
                name: entry.name,
                kind: entry.isTabServer ? "tab" : "ssh",
                host: HostResolver.cliHost(for: entry),
                ssh: entry.sshCommand ?? entry.interactiveSSHCommand,
                address: resolved,
                group: entry.group,
                state: entry.isTabServer ? connectionStateLabel(entry.id) : nil,
                isSelf: false,
                machine: serverMachines[entry.id]
            ))
        }
        return .array(rows)
    }

    /// How `tab pane list` and `tab tab list` identify `server`: the `--host`
    /// token, display name, and whether it is this Mac.
    func hostDescriptor(for server: ServerId) -> (host: String, name: String, local: Bool) {
        if server.isLocal { return ("local", Self.thisMac.name, true) }
        if let entry = settings.server(server) {
            return (HostResolver.cliHost(for: entry), entry.name, false)
        }
        return (server.description, serverName(server) ?? server.description, false)
    }

    /// Resolves a `--host` filter for `pane list` / `tab list` against this Mac
    /// and configured servers.
    func resolveHostFilter(_ selector: String) throws -> ServerId {
        let trimmed = selector.trimmingCharacters(in: .whitespaces)
        let word = trimmed.lowercased()
        guard !word.isEmpty else { throw ModelError("no host is named \(selector); run tab host list") }
        if word == "local" || word == ServerId.local.description || word == Self.thisMac.name.lowercased() {
            return .local
        }
        let servers = settings.servers
        let tiers: [[ServerEntry]] = [
            servers.filter { $0.id.description.lowercased() == word },
            servers.filter { ($0.sshCommand == nil ? $0.ssh : ($0.sshCommand ?? "")).lowercased() == word },
            servers.filter { $0.name.lowercased() == word },
            servers.filter { entry in
                guard let address = resolvedAddresses[entry.ssh]?.lowercased(), !address.isEmpty else { return false }
                let dest = address.split(whereSeparator: \.isWhitespace).first.map(String.init)
                return address == word || dest == word
            },
            HostResolver.isHexPrefix(word) ? servers.filter { $0.id.description.lowercased().hasPrefix(word) } : [],
        ]
        for (index, matches) in tiers.enumerated() where !matches.isEmpty {
            let collidesWithLocal = index == 4 && ServerId.local.description.hasPrefix(word)
            guard matches.count == 1, !collidesWithLocal, let entry = matches.first else {
                throw ModelError("\(trimmed) matches more than one host; use its ID from tab host list")
            }
            return entry.id
        }
        if HostResolver.isHexPrefix(word), ServerId.local.description.hasPrefix(word) {
            return .local
        }
        throw ModelError("no host is named \(trimmed); run tab host list")
    }

    private func connectionStateLabel(_ server: ServerId) -> String {
        switch connections[server]?.state {
        case .ready: "connected"
        case .connecting: "connecting"
        case .reconnecting: "reconnecting"
        case .needsUser: "needs-user"
        case .idle, nil: "disconnected"
        }
    }

    /// Sends every connected server the user's computers, marking which one
    /// it is, so its agents know where they run. Resolves SSH addresses first.
    func describeInfrastructure() {
        resolveAddresses()
        let description = infrastructure
        for (server, connection) in connections {
            guard let main = connection.main, connection.state.isReady else { continue }
            let received = description.received(by: server.description)
            guard describedInfrastructure[server] != received else { continue }
            describedInfrastructure[server] = received
            Task {
                do {
                    try await main.describeInfrastructure(received)
                } catch {
                    // The server still works, without telling its agents.
                    Log.app.debug("server \(server.description, privacy: .public) kept no infrastructure: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// Looks up each destination with `ssh -G` once, off the main thread,
    /// then describes the computers again with the addresses.
    private func resolveAddresses() {
        let pending = settings.servers.filter { $0.sshCommand == nil && !$0.ssh.isEmpty && resolvedAddresses[$0.ssh] == nil }
        guard !pending.isEmpty else { return }
        for entry in pending { resolvedAddresses[entry.ssh] = "" }
        Task.detached { [weak self] in
            var found: [String: String] = [:]
            for entry in pending {
                let port = entry.port.flatMap { UInt16(exactly: $0) }
                guard let target = try? SSHTarget(destination: entry.ssh, port: port, identity: entry.identityFile),
                      let login = try? target.login() else { continue }
                found[entry.ssh] = port.map { "\(login) -p \($0)" } ?? login
            }
            guard !found.isEmpty else { return }
            let resolved = found
            await MainActor.run { [weak self] in
                guard let self else { return }
                resolvedAddresses.merge(resolved) { _, new in new }
                describeInfrastructure()
            }
        }
    }
}
