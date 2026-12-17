import Foundation
import TabCore
import TabProtocol

/// Resolves `--host` selectors against Tab's configured computers and formats
/// `tab host list` entries when the desktop app isn't reachable.
public enum HostResolver {
    public enum Resolved: Equatable, Sendable {
        case local
        case remote(SSHTarget, name: String?, id: String?)
    }

    /// Plain-text columns `tab host list` prints.
    public static let columns = ["id", "name", "kind", "host", "state", "specs"]

    /// Validates the raw value after `--host` at parse time.
    public static func validateSelector(_ selector: String) throws -> String {
        let trimmed = selector.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw CLIError("SSH destination must not be empty") }
        guard !trimmed.hasPrefix("-") else { throw CLIError("SSH destination must not start with -") }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw CLIError("SSH destination must not contain control characters")
        }
        return trimmed
    }

    /// What `tab --host` should receive for `entry`: its SSH destination, or its
    /// display name when reached through a custom command.
    public static func cliHost(for entry: ServerEntry) -> String {
        if entry.sshCommand == nil, !entry.ssh.isEmpty { return entry.ssh }
        return entry.name
    }

    /// The `SSHTarget` for a configured `ServerEntry`.
    public static func target(for entry: ServerEntry) throws -> SSHTarget {
        if let command = entry.sshCommand, !command.isEmpty {
            return try SSHTarget.customCommand(command)
        }
        let port = entry.port.flatMap { UInt16(exactly: $0) }
        return try SSHTarget(destination: entry.ssh, port: port, identity: entry.identityFile)
    }

    /// Resolves `selector` to `.local` or `.remote`, checking configured
    /// `servers` and `infrastructure` before falling back to a raw SSH
    /// destination.
    public static func resolve(_ selector: String, servers: [ServerEntry] = [],
                               infrastructure: Infrastructure? = nil,
                               localName: String? = nil) throws -> Resolved {
        let trimmed = try validateSelector(selector)
        let word = trimmed.lowercased()
        let atSeat = isSeat(infrastructure)
        let localIds = localIdentifiers(infrastructure: infrastructure)
        let localNames = localComputerNames(infrastructure: infrastructure, localName: localName)

        if word == "local" || localIds.contains(word) || localNames.contains(word) {
            return .local
        }

        if let resolved = try matchServerEntries(trimmed, word: word, servers: servers,
                                                 infrastructure: infrastructure, localIds: localIds) {
            return resolved
        }

        if let infrastructure,
           let resolved = try matchInfrastructure(trimmed, word: word, infrastructure: infrastructure,
                                                  atSeat: atSeat, localIds: localIds, servers: servers) {
            return resolved
        }

        if isHexPrefix(word), localIds.contains(where: { $0.hasPrefix(word) }) {
            return .local
        }

        do {
            return .remote(try SSHTarget(destination: trimmed), name: nil, id: nil)
        } catch {
            throw CLIError(String(describing: error))
        }
    }

    /// Builds `tab host list` records from disk (`settings.json` and
    /// `infrastructure.json`) when the desktop app isn't running or over SSH.
    public static func list(servers: [ServerEntry], infrastructure: Infrastructure?,
                            localMachine: MachineInfo) -> [JSONValue] {
        let atSeat = isSeat(infrastructure)
        if !servers.isEmpty {
            let infraById = Dictionary(uniqueKeysWithValues: (infrastructure?.computers ?? []).map { ($0.id.lowercased(), $0) })
            var rows: [JSONValue] = [
                record(id: ServerId.local.description, name: localMachine.name, kind: "local",
                       host: "local", ssh: nil, address: nil, group: nil, state: "local",
                       isSelf: true, machine: localMachine),
            ]
            for entry in servers {
                let known = infraById[entry.id.description.lowercased()]
                let address = known?.address.flatMap { $0.isEmpty ? nil : $0 }
                rows.append(record(
                    id: entry.id.description,
                    name: entry.name,
                    kind: entry.isTabServer ? "tab" : "ssh",
                    host: cliHost(for: entry),
                    ssh: entry.sshCommand ?? entry.interactiveSSHCommand,
                    address: address,
                    group: entry.group,
                    state: nil,
                    isSelf: false,
                    machine: known?.machine
                ))
            }
            return rows
        }

        if let infrastructure, !infrastructure.computers.isEmpty {
            return infrastructure.computers.map { computer in
                let isSelf = computer.id == infrastructure.receiver
                let kind: String = isSelf ? "local" : (computer.role == .sshHost ? "ssh" : "tab")
                let host: String? = isSelf ? "local" : cliHost(for: computer, atSeat: atSeat)
                let ssh = sshHint(for: computer, atSeat: atSeat)
                let address = computer.address.flatMap { $0.isEmpty ? nil : $0 }
                return record(
                    id: computer.id,
                    name: computer.name,
                    kind: kind,
                    host: host,
                    ssh: isSelf ? nil : ssh,
                    address: isSelf ? nil : address,
                    group: computer.group,
                    state: isSelf ? "local" : nil,
                    isSelf: isSelf,
                    machine: computer.machine ?? (isSelf ? localMachine : nil)
                )
            }
        }

        return [
            record(id: ServerId.local.description, name: localMachine.name, kind: "local",
                   host: "local", ssh: nil, address: nil, group: nil, state: "local",
                   isSelf: true, machine: localMachine),
        ]
    }

    /// One JSON record for `tab host list`, shared by the app and offline CLI.
    public static func record(id: String, name: String, kind: String, host: String?, ssh: String?,
                              address: String?, group: String?, state: String?, isSelf: Bool,
                              machine: MachineInfo?) -> JSONValue {
        var fields: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "kind": .string(kind),
            "self": .bool(isSelf),
        ]
        if let host, !host.isEmpty { fields["host"] = .string(host) }
        if let ssh, !ssh.isEmpty { fields["ssh"] = .string(ssh) }
        if let address, !address.isEmpty { fields["address"] = .string(address) }
        if let group, !group.isEmpty { fields["group"] = .string(group) }
        if let state, !state.isEmpty { fields["state"] = .string(state) }
        if let machine {
            let summary = machine.summary
            if !summary.isEmpty { fields["specs"] = .string(summary) }
            var info: [String: JSONValue] = ["name": .string(machine.name)]
            if let chip = machine.chip { info["chip"] = .string(chip) }
            if let architecture = machine.architecture { info["architecture"] = .string(architecture) }
            if let cores = machine.cores { info["cores"] = .int(Int64(cores)) }
            if let memoryBytes = machine.memoryBytes { info["memoryBytes"] = .uint(memoryBytes) }
            if let system = machine.system { info["system"] = .string(system) }
            fields["machine"] = .object(info)
        }
        return .object(fields)
    }

    // MARK: - Matching

    private static func matchServerEntries(_ raw: String, word: String, servers: [ServerEntry],
                                           infrastructure: Infrastructure?,
                                           localIds: Set<String>) throws -> Resolved? {
        guard !servers.isEmpty else { return nil }
        let infraAddresses = Dictionary(uniqueKeysWithValues: (infrastructure?.computers ?? []).compactMap { computer -> (String, String)? in
            guard let address = computer.address, !address.isEmpty else { return nil }
            return (computer.id.lowercased(), address.lowercased())
        })

        let tiers: [[ServerEntry]] = [
            servers.filter { $0.id.description.lowercased() == word },
            servers.filter { ($0.sshCommand == nil ? $0.ssh : ($0.sshCommand ?? "")).lowercased() == word },
            servers.filter { $0.name.lowercased() == word },
            servers.filter { entry in
                guard let address = infraAddresses[entry.id.description.lowercased()] else { return false }
                return address == word || addressDestination(address) == word
            },
            isHexPrefix(word) ? servers.filter { $0.id.description.lowercased().hasPrefix(word) } : [],
        ]

        for (index, matches) in tiers.enumerated() where !matches.isEmpty {
            let collidesWithLocal = index == 4 && localIds.contains(where: { $0.hasPrefix(word) })
            guard matches.count == 1, !collidesWithLocal, let entry = matches.first else {
                throw CLIError("\(raw) matches more than one host; use its ID from tab host list")
            }
            guard entry.isTabServer else {
                throw CLIError("\(entry.name) is an SSH-only host without Tab; use \(entry.interactiveSSHCommand)")
            }
            do {
                return .remote(try target(for: entry), name: entry.name, id: entry.id.description)
            } catch {
                throw CLIError(String(describing: error))
            }
        }
        return nil
    }

    private static func matchInfrastructure(_ raw: String, word: String, infrastructure: Infrastructure,
                                            atSeat: Bool, localIds: Set<String>,
                                            servers: [ServerEntry]) throws -> Resolved? {
        let others = infrastructure.computers.filter { $0.id != infrastructure.receiver }
        guard !others.isEmpty else { return nil }

        let tiers: [[Infrastructure.Computer]] = [
            others.filter { $0.id.lowercased() == word },
            others.filter { computer in
                let candidates = [
                    cliHost(for: computer, atSeat: atSeat),
                    computer.address,
                    computer.address.flatMap(addressDestination),
                    computer.ssh.flatMap(interactiveSSHDestination),
                    computer.sshCommand,
                ].compactMap { $0?.lowercased() }
                return candidates.contains(word)
            },
            others.filter { $0.name.lowercased() == word },
            isHexPrefix(word) ? others.filter { $0.id.lowercased().hasPrefix(word) } : [],
        ]

        for (index, matches) in tiers.enumerated() where !matches.isEmpty {
            let collidesWithLocal = index == 3 && localIds.contains(where: { $0.hasPrefix(word) })
            guard matches.count == 1, !collidesWithLocal, let computer = matches.first else {
                throw CLIError("\(raw) matches more than one host; use its ID from tab host list")
            }
            guard computer.role != .sshHost else {
                let command = sshHint(for: computer, atSeat: atSeat) ?? "ssh"
                throw CLIError("\(computer.name) is an SSH-only host without Tab; use \(command)")
            }
            guard let target = try target(for: computer, atSeat: atSeat, trusting: servers) else {
                throw CLIError("\(computer.name) has no SSH address configured in Tab; pass user@host to --host")
            }
            return .remote(target, name: computer.name, id: computer.id)
        }
        return nil
    }

    private static func isSeat(_ infrastructure: Infrastructure?) -> Bool {
        guard let infrastructure, let receiver = infrastructure.receiver else { return true }
        return infrastructure.computers.first { $0.id == receiver }?.role == .seat
    }

    private static func localIdentifiers(infrastructure: Infrastructure?) -> Set<String> {
        var ids: Set<String> = [ServerId.local.description.lowercased()]
        if let receiver = infrastructure?.receiver, !receiver.isEmpty {
            ids.insert(receiver.lowercased())
        }
        return ids
    }

    private static func localComputerNames(infrastructure: Infrastructure?, localName: String?) -> Set<String> {
        var names: Set<String> = []
        if let infrastructure, let receiver = infrastructure.receiver,
           let here = infrastructure.computers.first(where: { $0.id == receiver }) {
            names.insert(here.name.lowercased())
        } else if let localName, !localName.isEmpty {
            names.insert(localName.lowercased())
        }
        return names
    }

    static func cliHost(for computer: Infrastructure.Computer, atSeat: Bool) -> String? {
        if atSeat {
            if let ssh = computer.ssh, let dest = interactiveSSHDestination(ssh) { return dest }
            if let command = computer.sshCommand, !command.isEmpty { return computer.name }
            if let address = computer.address, !address.isEmpty { return addressDestination(address) ?? address }
            return nil
        }
        if let address = computer.address, !address.isEmpty { return addressDestination(address) ?? address }
        if let ssh = computer.ssh, let dest = interactiveSSHDestination(ssh) { return dest }
        return nil
    }

    static func sshHint(for computer: Infrastructure.Computer, atSeat: Bool) -> String? {
        if atSeat {
            if let command = computer.sshCommand, !command.isEmpty { return command }
            if let ssh = computer.ssh, !ssh.isEmpty { return ssh }
        }
        if let address = computer.address, !address.isEmpty { return "ssh \(address)" }
        return computer.sshCommand ?? computer.ssh
    }

    /// `infrastructure.json` is metadata anyone with the server's socket can write, so its
    /// custom command runs only when it is one the person saved in this computer's own
    /// `settings.json` (`trusting`); otherwise the computer's plain SSH address is used.
    static func target(for computer: Infrastructure.Computer, atSeat: Bool,
                       trusting servers: [ServerEntry] = []) throws -> SSHTarget? {
        if atSeat {
            if let command = trustedCommand(for: computer, servers: servers) {
                return try SSHTarget.customCommand(command)
            }
            if let ssh = computer.ssh, let target = try parseInteractiveSSH(ssh) { return target }
            if let address = computer.address, !address.isEmpty { return try parseAddress(address) }
            return nil
        }
        if let address = computer.address, !address.isEmpty {
            return try parseAddress(address)
        }
        if let ssh = computer.ssh, let target = try parseInteractiveSSH(ssh) {
            return target
        }
        return nil
    }

    /// `computer`'s custom command, if a server saved in `settings.json` has the same one.
    static func trustedCommand(for computer: Infrastructure.Computer, servers: [ServerEntry]) -> String? {
        guard let command = computer.sshCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return nil
        }
        let trusted = servers.contains { entry in
            guard let saved = entry.sshCommand?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return saved == command && entry.id.description.lowercased() == computer.id.lowercased()
        }
        return trusted ? command : nil
    }

    /// Parses `"user@host"` or `"user@host -p 2222"`, as `AppModel.resolveAddresses` writes it.
    static func parseAddress(_ text: String) throws -> SSHTarget {
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first else { throw CLIError("SSH destination must not be empty") }
        var port: UInt16?
        if parts.count == 3, parts[1] == "-p", let parsed = UInt16(parts[2]) {
            port = parsed
        }
        return try SSHTarget(destination: first, port: port)
    }

    /// Extracts the host/alias from `"ssh [-p PORT] [-i KEY] DEST"`.
    static func interactiveSSHDestination(_ text: String) -> String? {
        (try? parseInteractiveSSH(text))?.destination
    }

    /// Parses `"ssh [-p PORT] [-i KEY] [--] DEST"`, as `ServerEntry.interactiveSSHCommand` writes it.
    static func parseInteractiveSSH(_ text: String) throws -> SSHTarget? {
        let words = try Executable.commandArguments(text)
        guard words.first == "ssh" else { return nil }
        var port: UInt16?
        var identity: String?
        var destination: String?
        var index = 1
        while index < words.count {
            let word = words[index]
            if word == "--" {
                // Everything after `--` is the destination, as ssh reads it.
                if index + 1 < words.count { destination = words[index + 1] }
                break
            } else if word == "-p", index + 1 < words.count {
                port = UInt16(words[index + 1])
                index += 2
            } else if word == "-i", index + 1 < words.count {
                identity = words[index + 1]
                index += 2
            } else if !word.hasPrefix("-") {
                destination = word
                index += 1
            } else {
                index += 1
            }
        }
        guard let destination else { return nil }
        return try SSHTarget(destination: destination, port: port, identity: identity)
    }

    private static func addressDestination(_ address: String) -> String? {
        address.split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    public static func isHexPrefix(_ word: String) -> Bool {
        word.count >= 4 && word.count < 36
            && word.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef-").contains($0) }
    }
}
