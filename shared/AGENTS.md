# Tab shared code

The Swift package both apps build on: the Mac app (`../macos`) and the iPhone and iPad app (`../ios`) depend on it by path, so they always speak the same protocol. Paths and commands below are relative to `shared/`; read the root `AGENTS.md` first.

## Commands

```sh
swift build
swift test --filter TabProtocolTests  # one module; plain `swift test` runs all
scripts/validate.sh                   # warnings-as-errors build and tests on the Mac
```

A change is finished only when the root `scripts/validate.sh shared macos ios` passes: the iOS build of this package runs only in `ios/`.

## Modules

| Module          | What                                                                           | Mac re-export |
| --------------- | ------------------------------------------------------------------------------ | ------------- |
| `TabProtocol`   | Messages, framing, screen rows and their binary codec. No dependencies.        | `TabCore`     |
| `TabCommon`     | Release versions, loggers, terminal themes, chrome tokens, icons (`AppIcon`, file-type and command rules) and the tab reducer. | `TabCore`     |
| `TabConnection` | The `tabd` client over any `ByteStream`: requests, grids, reconnects, tunnels. | `TabClient`   |

## Why & Invariants

- **Platform-neutral:** Foundation and `os` only — no AppKit, UIKit, processes, sockets or Keychain. Each app brings its own transport (Unix socket and SSH on the Mac, pinned TLS on iOS) and platform code; when shared code needs one, take it as a parameter. Keep `#if os(...)` to constants such as the log subsystem, and put app-only additions in an extension in that app (as `TabCore` extends `Release` and `Log`).
- **One protocol version:** the Mac app, `tabd`, the CLI and the iOS app all speak `ProtocolVersion.current`; a peer on another version is refused at the handshake. A breaking change bumps `ProtocolVersion`, moves `Tests/TabProtocolTests/Fixtures` to the new version's folder and regenerates them (`TAB_UPDATE_FIXTURES=1`). No feature flags, fallbacks or decoders for peers or data from older builds.
- **Public API:** everything the apps use is `public`; keep the rest `internal` and test it here with `@testable import`.
- **Dependencies:** none beyond Apple frameworks.
