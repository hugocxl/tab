# Tab for Mac

Native macOS terminal workspace written only in Swift for macOS 27+ on Apple silicon. No Linux or Intel paths, no no-op settings. Paths and commands below are relative to `macos/`; read the root `AGENTS.md` first.

## Commands

```sh
scripts/build-ghostty.sh          # once: builds vendor/GhosttyVT.xcframework (needs Zig 0.17)
swift build
swift test --filter TabCoreTests  # one module; plain `swift test` runs all
scripts/run-dev.sh                # bundle and relaunch this checkout's isolated dev app
scripts/stop.sh                   # quit this checkout's dev app and stop its tabd
scripts/validate.sh               # warnings-as-errors build, tests, debug bundle
```

A change is finished only when the root `scripts/validate.sh macos` passes (`shared macos ios` when touching `../shared`). If a task opened a dev app, run `scripts/stop.sh` before finishing so it and its `tabd` do not stay running.

## Why & Invariants

- **Executable naming:** the AppKit app is `TabDesktop` (not `Tab`) because `Tab` and the `tab` CLI collide on case-insensitive APFS.
- **Bundle ID:** the Mac app stays `com.hugocorta.tab` (dev builds `com.hugocorta.tab-dev[.<hash>]`, set in `TabCore/Release.swift` and `scripts/bundle.sh`) for the installed base: the updater only installs a build signed with that identifier, and macOS keys app data and permissions to it, so a rename would strand existing installs. The iOS app is `com.hugocxl.tab`.
- **Process ownership:** `tabd` owns terminals, agents, repositories, projects, tabs, Git, and files and outlives the app; `TabApp` never links `TabServer`. `tabd` starts only from the desktop (Aqua) session (`DesktopSession`): an ssh login or daemon never starts it, since it would lose the login keychain that agent CLIs sign in with. Right-sidebar plugins build as lazy `.bundle`s via `scripts/build-plugins.sh` and are never linked into `TabDesktop`.
- **One protocol version:** app, `tabd` and CLI all speak `ProtocolVersion.current` (see `../shared/AGENTS.md`); a breaking change bumps it and regenerates the fixtures. No code checks what a server supports, falls back for an older one, or reads data from older builds.
- **Backpressure & threading:** one screen frame in flight per client (newer output merges into the waiting frame; terminals/control beat video/tunnels). `libghostty-vt` is not thread-safe — one serial queue owns each session's terminal. `tabd` serves its main queue because CoreSimulator delivers callbacks there.
- **UI & tokens:** AppKit throughout (SwiftUI only for Settings forms and static dialogs, never on the terminal path). Hot paths (renderer, split layout, sidebar) do no per-frame allocations and use no polling timers. Shortcuts come only from `ShortcutCatalog`, colors from `AppTheme`, glass from `GlassView.Style`, and icons through `AppIcon`/`ChromeIcon`: SF Symbols outlines for every UI glyph, `@hugocxl/icons` only for AI provider logos (`AgentLogo`) and file-type icons (`FileIcon`; stroke set, two-tone set in the Explorer file tree). No other icon packages or local SVGs.
- **Terminology:** a **tab** is a sidebar card holding a split layout; a **pane** is one terminal/agent/browser/simulator/editor/diff inside a tab. A **repository** is a folder in the server's catalog (Home, a folder the user added, or a Git worktree; `RepositoryDescriptor`, `tab repo`); a **project** is a managed folder with a coordinator agent, threads, shared instructions, memory and files (`ProjectConfig`, `tab thread`), kept as a catalog entry of kind `.project`. A project links any number of repositories by reference (never owning them), and a thread's **lane** is the worktrees it works in, one per repository on one branch, which the project makes, merges into each base and removes (`ProjectLane`, `tab thread merge`). A **queued** thread starts once the ones it follows are done (`QueuedThreads`, `--after`); between a thread finishing and its report, Tab reads its lane, runs its check and merges it (`AgentThreadSettling`, `--check`, `--merge`). Never call a repository a project. Keep these words exact in code, docs, and UI.
- **Worktrees:** each linked worktree builds its own `Tab Dev (<worktree>)` with its own bundle ID, profile folder, and `tabd`. Launch only via `scripts/run-dev.sh` (shells inside Tab export `TAB_DIR`, which would attach a bare `open` to another profile). Never use bare `git stash`.
- **Dependencies:** no third-party packages beyond Apple frameworks, `@hugocxl/icons`, and vendored `libghostty-vt` without maintainer approval. Keep the root `THIRD_PARTY_NOTICES.md` updated for adapted code/artwork.
- **Tests:** test real risks (data loss, protocol compatibility, concurrency, regressions), not defaults. Keep temporary `TAB_DIR` socket paths short (`SUN_LEN`).
