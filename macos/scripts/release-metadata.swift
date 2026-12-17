// Writes the schema-1 feed from the final DMG and its bundled build metadata,
// signed with the release key in UPDATE_SIGNING_KEY (base64 Ed25519) when set.
// Usage: swift scripts/release-metadata.swift <app> <dmg> <team-id|-> <output> [plugin-zip...]
// Each plugin zip, named TabPlugin-<id>-<version>-arm64.zip, is listed under
// "plugins" with its address, SHA-256 and size; "pluginsSignature" signs those
// separately, so the app's "signature" message stays what installed apps check.
import CryptoKit
import Foundation

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw NSError(domain: "TabRelease", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

func buildInfo(_ app: URL, _ name: String) throws -> NSDictionary {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = app.appendingPathComponent("Contents/MacOS/\(name)")
    process.arguments = ["--build-info"]
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "\(name) --build-info failed")
    guard let info = try JSONSerialization.jsonObject(with: data) as? NSDictionary else {
        throw NSError(domain: "TabRelease", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid build metadata from \(name)"])
    }
    return info
}

func sha256(_ file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

do {
    try require(CommandLine.arguments.count >= 5, "Expected <app> <dmg> <team-id|-> <output> [plugin-zip...]")
    let app = URL(fileURLWithPath: CommandLine.arguments[1])
    let dmg = URL(fileURLWithPath: CommandLine.arguments[2])
    let team = CommandLine.arguments[3]
    let info = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil) as! [String: Any]
    guard let version = (info["TabVersion"] ?? info["CFBundleShortVersionString"]) as? String,
          let minimum = info["LSMinimumSystemVersion"] as? String else {
        throw NSError(domain: "TabRelease", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing bundle version or minimum macOS"])
    }
    try require(version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?$"#, options: .regularExpression) != nil,
                "The updater needs an X.Y.Z or X.Y.Z-beta.N release version")
    try require(dmg.lastPathComponent == "Tab-\(version)-arm64.dmg", "Unexpected DMG filename")
    try require(team == "-" || team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil,
                "Invalid Apple team identifier")
    let server = try buildInfo(app, "tabd")
    let client = try buildInfo(app, "tab")
    try require(client == server && server["version"] as? String == version,
                "The bundled client and server must match the release version and build info")
    guard let versions = server["protocol"] as? [Int], !versions.isEmpty,
          versions.allSatisfy({ (1...65535).contains($0) }), server["compatibility"] as? Int != nil else {
        throw NSError(domain: "TabRelease", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid protocol build info"])
    }
    let size = try dmg.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    try require(size > 0 && size <= 2 * 1024 * 1024 * 1024, "Invalid DMG size")
    let digest = try sha256(dmg)
    let releaseURL = "https://github.com/hugocxl/tab/releases/download/v\(version)/"
    let url = releaseURL + dmg.lastPathComponent
    var plugins: [String: [String: Any]] = [:]
    var pluginLines: [String] = []
    for path in CommandLine.arguments.dropFirst(5) {
        let zip = URL(fileURLWithPath: path)
        let name = zip.lastPathComponent
        let prefix = "TabPlugin-", suffix = "-\(version)-arm64.zip"
        try require(name.hasPrefix(prefix) && name.hasSuffix(suffix) && name.count > prefix.count + suffix.count,
                    "Unexpected plugin zip filename \(name)")
        let id = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        try require(id.range(of: #"^[a-z0-9][a-z0-9-]*$"#, options: .regularExpression) != nil, "Invalid plugin id \(id)")
        try require(plugins[id] == nil, "Duplicate plugin \(id)")
        let pluginSize = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try require(pluginSize > 0 && pluginSize <= 512 * 1024 * 1024, "Invalid size for plugin \(id)")
        let pluginURL = releaseURL + name
        let pluginDigest = try sha256(zip)
        plugins[id] = ["url": pluginURL, "sha256": pluginDigest, "size": pluginSize]
        pluginLines.append([id, pluginURL, pluginDigest, String(pluginSize)].joined(separator: "\t"))
    }
    let asset: [String: Any] = ["url": url, "sha256": digest, "size": size]
    var manifest: [String: Any] = [
        "schema": 1, "version": version, "platforms": ["macos-aarch64": asset],
        "buildInfo": server, "protocolVersions": versions,
        "teamID": team == "-" ? NSNull() : team as Any,
        "minimumSystemVersion": minimum,
    ]
    if !plugins.isEmpty { manifest["plugins"] = plugins }
    // The same fields, in the same order, as UpdateManifest.signedMessage.
    if let key = ProcessInfo.processInfo.environment["UPDATE_SIGNING_KEY"], !key.isEmpty {
        guard let raw = Data(base64Encoded: key), let signer = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
            throw NSError(domain: "TabRelease", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid UPDATE_SIGNING_KEY"])
        }
        let message = ["tab-update-1", version, url, digest, String(size), minimum].joined(separator: "\n")
        manifest["signature"] = try signer.signature(for: Data(message.utf8)).base64EncodedString()
        if !plugins.isEmpty {
            // "tab-plugins-1", the version, then one id<TAB>url<TAB>sha256<TAB>size line per plugin, sorted.
            let pluginsMessage = "tab-plugins-1\n\(version)\n" + pluginLines.sorted().joined(separator: "\n")
            manifest["pluginsSignature"] = try signer.signature(for: Data(pluginsMessage.utf8)).base64EncodedString()
        }
    }
    var data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0a)
    try data.write(to: URL(fileURLWithPath: CommandLine.arguments[4]), options: .atomic)
} catch {
    FileHandle.standardError.write(Data("release metadata: \(error.localizedDescription)\n".utf8))
    exit(1)
}
