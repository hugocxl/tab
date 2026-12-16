import Foundation
import TabClient
import TabCore
import TabProtocol

/// `tab host list` and `--host` resolution against Tab's configured computers.
enum Hosts {
    static func run(_ command: CLIHost, json: Bool) throws {
        switch command {
        case .list:
            try list(json: json)
        }
    }

    static func list(json: Bool) throws {
        if !App.overSSH {
            do {
                let reply = try App.call(.hosts, timeout: try App.replyTime(), startApp: false)
                guard case .array(let rows) = reply else { throw CLIError("invalid reply from Tab") }
                return Output.list(rows, columns: HostResolver.columns, json: json)
            } catch AppSocketError.notRunning {
                // Fall back to settings.json and infrastructure.json below.
            } catch AppSocketError.failed(let message) where message.hasPrefix("unknown command") {
                // An older running app doesn't answer `hosts`; fall back to disk.
            }
        }
        let (servers, infrastructure) = loadConfiguration()
        let rows = HostResolver.list(servers: servers, infrastructure: infrastructure, localMachine: MachineInfo.current())
        Output.list(rows, columns: HostResolver.columns, json: json)
    }

    /// Resolves a `--host` selector against this profile's `settings.json` and
    /// `infrastructure.json`, falling back to a raw SSH destination.
    static func resolve(_ selector: String?) throws -> HostResolver.Resolved {
        guard let selector else { return .local }
        let (servers, infrastructure) = loadConfiguration()
        return try HostResolver.resolve(selector, servers: servers, infrastructure: infrastructure,
                                        localName: MachineInfo.current().name)
    }

    /// Resolves a `--host` selector to an `SSHTarget`, or `nil` when it names
    /// this computer.
    static func resolveTarget(_ selector: String?) throws -> SSHTarget? {
        switch try resolve(selector) {
        case .local: nil
        case .remote(let target, _, _): target
        }
    }

    private static func loadConfiguration() -> ([ServerEntry], Infrastructure?) {
        guard let dirs = try? TabDirs.profile() else { return ([], nil) }
        let servers: [ServerEntry]
        if let data = try? Data(contentsOf: dirs.settings),
           let settings = try? Settings.decode(data, path: dirs.settings.path) {
            servers = settings.servers
        } else {
            servers = []
        }
        let infrastructure = Infrastructure.read(from: dirs.infrastructure)
        return (servers, infrastructure)
    }
}
