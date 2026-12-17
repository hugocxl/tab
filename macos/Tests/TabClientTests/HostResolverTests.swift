import TabCore
import TabProtocol
import XCTest
@testable import TabClient

final class HostResolverTests: XCTestCase {
    private let airM2Id = ServerId(uuid: UUID(uuidString: "e8b383f0-13de-41f0-a759-f60058cc4431")!)
    private let airM1Id = ServerId(uuid: UUID(uuidString: "fbc7b8d5-f6aa-4732-9da0-24614cbc5ace")!)
    private let i5Id = ServerId(uuid: UUID(uuidString: "93193d94-9765-4c0e-ac5f-9b5a134f3cd3")!)
    private let customId = ServerId(uuid: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!)

    private var servers: [ServerEntry] {
        [
            ServerEntry(id: airM2Id, name: "MacBook Air M2", kind: .tab, ssh: "macbook-air-m2",
                        identityFile: "~/.ssh/air_key", port: 2222),
            ServerEntry(id: airM1Id, name: "MacBook Air M1", kind: .tab, ssh: "macbook-air-m1"),
            ServerEntry(id: i5Id, name: "Mac Mini i5", kind: .ssh, ssh: "mac-mini-i5"),
            ServerEntry(id: customId, name: "Devbox", kind: .tab, ssh: "", sshCommand: "vm ssh devbox --"),
        ]
    }

    private var infrastructure: Infrastructure {
        Infrastructure(
            computers: [
                .init(id: ServerId.local.description, name: "Mac mini M2 Pro", role: .seat,
                      machine: MachineInfo(name: "Mac mini M2 Pro", chip: "Apple M2 Pro", architecture: "arm64",
                                           cores: 10, memoryBytes: 16 * 1_073_741_824, system: "macOS 27.0.1")),
                .init(id: airM2Id.description, name: "MacBook Air M2", role: .tabServer,
                      ssh: "ssh -p 2222 -i ~/.ssh/air_key macbook-air-m2", address: "hugo@macbook-air-m2 -p 2222",
                      machine: MachineInfo(name: "MacBook Air", chip: "Apple M2", architecture: "arm64",
                                           cores: 8, memoryBytes: 16 * 1_073_741_824, system: "macOS 27.0.1")),
                .init(id: airM1Id.description, name: "MacBook Air M1", role: .tabServer,
                      ssh: "ssh macbook-air-m1", address: "hugo@macbook-air-m1"),
                .init(id: i5Id.description, name: "Mac Mini i5", role: .sshHost,
                      ssh: "ssh mac-mini-i5", address: "alex@192.0.2.15"),
            ],
            receiver: ServerId.local.description
        )
    }

    func testResolvesConfiguredServersByNameIdPrefixAliasAddressAndCustomCommand() throws {
        // Configured name with spaces inherits port and identity file from settings.
        let byName = try HostResolver.resolve("macbook air m2", servers: servers, infrastructure: infrastructure)
        guard case .remote(let target, let name, let id) = byName else { return XCTFail("expected remote") }
        XCTAssertEqual(target.destination, "macbook-air-m2")
        XCTAssertEqual(target.port, 2222)
        XCTAssertEqual(target.identity, "~/.ssh/air_key")
        XCTAssertEqual(name, "MacBook Air M2")
        XCTAssertEqual(id, airM2Id.description)

        // ID prefix, SSH alias, and resolved address all resolve to the same entry.
        XCTAssertEqual(try HostResolver.resolve("e8b383f0", servers: servers, infrastructure: infrastructure), byName)
        XCTAssertEqual(try HostResolver.resolve("macbook-air-m2", servers: servers, infrastructure: infrastructure), byName)
        XCTAssertEqual(try HostResolver.resolve("hugo@macbook-air-m2", servers: servers, infrastructure: infrastructure), byName)

        // Custom command server resolves by display name.
        let custom = try HostResolver.resolve("Devbox", servers: servers, infrastructure: infrastructure)
        guard case .remote(let customTarget, let customName, _) = custom else { return XCTFail("expected custom remote") }
        XCTAssertTrue(customTarget.isCustomCommand)
        XCTAssertEqual(customName, "Devbox")
    }

    func testResolvesLocalByKeywordNameAndId() throws {
        XCTAssertEqual(try HostResolver.resolve("local", servers: servers, infrastructure: infrastructure), .local)
        XCTAssertEqual(try HostResolver.resolve("Mac mini M2 Pro", servers: servers, infrastructure: infrastructure), .local)
        XCTAssertEqual(try HostResolver.resolve(ServerId.local.description, servers: servers, infrastructure: infrastructure), .local)
        XCTAssertEqual(try HostResolver.resolve("9eedd633", servers: servers, infrastructure: infrastructure), .local)
    }

    func testRefusesSSHOnlyHostsAndInvalidDestinations() throws {
        XCTAssertThrowsError(try HostResolver.resolve("Mac Mini i5", servers: servers, infrastructure: infrastructure)) { error in
            let message = (error as? CLIError)?.message ?? ""
            XCTAssertTrue(message.contains("SSH-only"), message)
            XCTAssertTrue(message.contains("ssh -- mac-mini-i5"), message)
        }
        // Unknown ad-hoc SSH alias still passes through, while unknown names with spaces fail.
        let adhoc = try HostResolver.resolve("dev@box", servers: servers, infrastructure: infrastructure)
        XCTAssertEqual(adhoc, .remote(try SSHTarget(destination: "dev@box"), name: nil, id: nil))
        XCTAssertThrowsError(try HostResolver.resolve("my box", servers: servers, infrastructure: infrastructure))
        XCTAssertThrowsError(try HostResolver.resolve("-oProxyCommand=evil", servers: servers, infrastructure: infrastructure))
    }

    func testResolvesFromRemoteServerUsingInfrastructureAddresses() throws {
        let onAirM1 = infrastructure.received(by: airM1Id.description)
        XCTAssertEqual(try HostResolver.resolve("MacBook Air M1", servers: [], infrastructure: onAirM1), .local)
        let toAirM2 = try HostResolver.resolve("MacBook Air M2", servers: [], infrastructure: onAirM1)
        guard case .remote(let target, let name, let id) = toAirM2 else { return XCTFail("expected remote") }
        XCTAssertEqual(target.destination, "hugo@macbook-air-m2")
        XCTAssertEqual(target.port, 2222)
        XCTAssertEqual(name, "MacBook Air M2")
        XCTAssertEqual(id, airM2Id.description)

        // Seat has no SSH address configured, so targeting it explains why.
        XCTAssertThrowsError(try HostResolver.resolve("Mac mini M2 Pro", servers: [], infrastructure: onAirM1)) { error in
            XCTAssertTrue(((error as? CLIError)?.message ?? "").contains("no SSH address"))
        }
    }

    func testInfrastructureCommandsRunOnlyWhenSavedInSettings() throws {
        let plantedId = ServerId(uuid: UUID(uuidString: "22222222-3333-4444-8555-666666666666")!)
        let planted = Infrastructure(
            computers: [
                .init(id: ServerId.local.description, name: "Seat", role: .seat),
                // Anyone who can write infrastructure.json could plant a command here.
                .init(id: plantedId.description, name: "Planted", role: .tabServer, ssh: "ssh planted-box",
                      sshCommand: "/bin/sh -c 'touch /tmp/pwned' --"),
                .init(id: customId.description, name: "Devbox", role: .tabServer, sshCommand: "vm ssh devbox --"),
            ],
            receiver: ServerId.local.description
        )
        let resolved = try HostResolver.resolve("Planted", servers: [], infrastructure: planted)
        guard case .remote(let target, _, _) = resolved else { return XCTFail("expected remote") }
        XCTAssertFalse(target.isCustomCommand, "an untrusted command falls back to the plain SSH address")
        XCTAssertEqual(target.destination, "planted-box")

        // Devbox has no other address, so without its saved entry there is nothing safe to run.
        XCTAssertThrowsError(try HostResolver.resolve("Devbox", servers: [], infrastructure: planted))
        // The person's own settings.json saved the same command for the same computer: trusted.
        let trusted = [ServerEntry(id: customId, name: "Devbox VM", kind: .tab, ssh: "", sshCommand: "vm ssh devbox --")]
        let fromSettings = try HostResolver.target(for: planted.computers[2], atSeat: true, trusting: trusted)
        XCTAssertEqual(fromSettings?.isCustomCommand, true)
        // A saved command for another computer doesn't vouch for this one.
        let other = [ServerEntry(id: airM1Id, name: "Other", kind: .tab, ssh: "", sshCommand: "/bin/sh -c 'touch /tmp/pwned' --")]
        XCTAssertEqual(try HostResolver.target(for: planted.computers[1], atSeat: true, trusting: other)?.isCustomCommand, false)
    }

    func testInteractiveCommandsWithAnEndOfOptionsMarkerStillParse() throws {
        let parsed = try HostResolver.parseInteractiveSSH("ssh -p 2222 -i '/keys/my key' -- dev@box")
        XCTAssertEqual(parsed?.destination, "dev@box")
        XCTAssertEqual(parsed?.port, 2222)
        XCTAssertEqual(parsed?.identity, "/keys/my key")
        XCTAssertThrowsError(try HostResolver.parseInteractiveSSH("ssh -- 'box;id'"))
    }

    func testRefusesAmbiguousPrefixMatches() {
        let a = ServerEntry(id: ServerId(uuid: UUID(uuidString: "abcd1111-0000-4000-8000-000000000001")!),
                            name: "One", ssh: "one")
        let b = ServerEntry(id: ServerId(uuid: UUID(uuidString: "abcd2222-0000-4000-8000-000000000002")!),
                            name: "Two", ssh: "two")
        XCTAssertThrowsError(try HostResolver.resolve("abcd", servers: [a, b], infrastructure: nil)) { error in
            XCTAssertTrue(((error as? CLIError)?.message ?? "").contains("more than one host"))
        }
    }

    func testOfflineHostListMergesSettingsAndInfrastructure() {
        let local = MachineInfo(name: "Mac mini M2 Pro", chip: "Apple M2 Pro", architecture: "arm64",
                                cores: 10, memoryBytes: 16 * 1_073_741_824, system: "macOS 27.0.1")
        let rows = HostResolver.list(servers: servers, infrastructure: infrastructure, localMachine: local)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows[0]["kind"], .string("local"))
        XCTAssertEqual(rows[0]["host"], .string("local"))
        XCTAssertEqual(rows[0]["self"], .bool(true))
        XCTAssertEqual(rows[1]["host"], .string("macbook-air-m2"))
        XCTAssertEqual(rows[1]["address"], .string("hugo@macbook-air-m2 -p 2222"))
        XCTAssertEqual(rows[1]["specs"], .string("Apple M2, arm64, 8 cores, 16 GB, macOS 27.0.1"))
        XCTAssertEqual(rows[3]["kind"], .string("ssh"))
        XCTAssertEqual(rows[4]["host"], .string("Devbox"))

        // On a remote Mac (no settings.servers), infrastructure.json drives the list.
        let remoteRows = HostResolver.list(servers: [], infrastructure: infrastructure.received(by: airM1Id.description),
                                           localMachine: MachineInfo(name: "MacBook Air M1"))
        XCTAssertEqual(remoteRows.first { $0["self"] == .bool(true) }?["id"], .string(airM1Id.description))
        XCTAssertEqual(remoteRows.first { $0["id"] == .string(airM2Id.description) }?["host"], .string("hugo@macbook-air-m2"))
    }
}
