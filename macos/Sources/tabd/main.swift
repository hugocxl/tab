import Darwin
import Foundation
import TabCore
import TabProtocol
import TabServer

// `tabd --socket PATH --settings PATH --log PATH`, with `TAB_DIR` selecting
// the profile folder. Started detached by the app or the CLI.

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("tabd: \(message)\n".utf8))
    exit(code)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments {
case ["--build-info"]:
    do {
        FileHandle.standardOutput.write(try JSONEncoder().encode(BuildInfo(version: Release.version)))
        exit(0)
    } catch {
        fail("\(error)", code: 1)
    }
case ["--version"], ["-V"]:
    print("tabd \(Release.version)")
    exit(0)
case ["--help"], ["-h"]:
    print("Usage: tabd [--socket PATH --settings PATH --log PATH]\n       tabd --help | --version | --build-info")
    exit(0)
default:
    break
}

let configuration: ServerConfiguration
do {
    configuration = try ServerConfiguration.parse(arguments)
} catch {
    fail("\(error)", code: 2)
}

do {
    try FileManager.default.createDirectory(at: configuration.dirs.root.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try TabDirs.ownFolder(configuration.dirs.root)
    try ServerLog.open(configuration.log)
} catch {
    fail("cannot open the log: \(error)", code: 1)
}

do {
    let server = try Server(configuration: configuration)
    let git = GitService(repositories: server, events: server)
    git.writeText = { [server] instructions, input, directory in
        try server.writeText(instructions: instructions, input: input, directory: directory)
    }
    server.install(ServerServices(
        git: git,
        worktreeGuard: git.operationGuard,
        files: FilesService(repositories: server, events: server),
        detector: AgentDetector(),
        remote: RemoteAccess(dirs: configuration.dirs, server: server.info, events: server),
        simulators: SimulatorService(events: server)))
    try server.run()
} catch let error as ServerStartError {
    ServerLog.error("\(error)")
    if case .alreadyRunning = error { fail("\(error)", code: 0) }
    fail("\(error)", code: 1)
} catch {
    ServerLog.error("server failed: \(error)")
    fail("\(error)", code: 1)
}
