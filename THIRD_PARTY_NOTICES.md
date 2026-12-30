# Third-party notices

Tab includes the following third-party software and artwork. Each remains under
its original copyright and license.

## Ghostty

The terminal engine is libghostty-vt, built from Ghostty and statically linked
into `tabd`.

Source: https://github.com/ghostty-org/ghostty

MIT License

Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## T3 Code

Tab includes rules and rendering adapted from T3 Code:

- The file-name override rules used by the file-icon resolver.
- The terminal-output rendering of tool results: SGR contrast correction and the
  64-line live window with a bounded scrollback tail.
- The rules Antigravity follows to find skills (roots, `skills.json` and plugins) and to
  fold `ask_question`'s "Other" fields, as documented by T3 Code's Antigravity driver.
- Antigravity's error, quota-reset and broken-session patterns, its subagent and
  swarm record reading, and its MCP startup check (`AntigravityTurnOutcome.swift`,
  `AntigravityChildWork.swift`, `AntigravityMCPStartup.swift`).
- The ACP registry's validation, search ranking and install rules, the per-agent ACP
  habits (Copilot, Devin, Claude ACP, Kimi Code, Mistral Vibe, Factory Droid, OMP,
  OpenCode, Hermes, GLM), learned per-model options, session pages, MCP-over-ACP and MCP
  tool identity, and Vercel fx's model, mode, subagent and `SKILL.md` rules
  (`AcpRegistryService.swift`, `AcpRegistryInstaller.swift`, `AcpRegistryQuirks.swift`,
  `AcpLearnedModelOptions.swift`, `AcpMcpBridge.swift`, `FxAcpSupport.swift`).
- Codex's agent threads, background terminals, service tiers, `additionalContext` chunking
  and restoring, MCP startup reporting, reset-credit redemption and in-app sign-in, as T3
  Code's Codex adapter and provider drive them (`CodexSubagentTracker.swift`,
  `CodexBackgroundTerminals.swift`, `CodexServiceTier.swift`, `CodexContextInjection.swift`,
  `CodexMcpServers.swift`, `AgentResetCreditCoordinator.swift`, `CodexCliAuthService.swift`).
- Claude Code's task list, live shell output, auto-memory rollback, workflow progress,
  interrupted-turn resume, skill and plugin discovery with native skill dispatch, and
  cloud model routes, as T3 Code's Claude adapter and drivers read them
  (`ClaudeTaskList.swift`, `ClaudeTaskOutputTail.swift`, `ClaudeAutoMemoryRollback.swift`,
  `ClaudeWorkflowProgress.swift`, `ClaudeSessionTranscript.swift`, `ClaudeSkills.swift`,
  `ClaudeCodeModelRoutes.swift`).
- OpenCode's HTTP/SSE v1 and v2 server integration, shared server lifecycle, model
  variant catalog, permission/question replies and usage-limit fallback
  (`OpenCodeClient.swift`, `OpenCodeServerManager.swift`, `OpenCodeRuntime.swift`,
  `OpenCodeUsageLimits.swift`).
- Pi's JSON-RPC stdio wire and injected extension, the compatibility manifest tiers,
  structured drafting schemas, incremental local usage scanning, in-app auth flows and
  replay-gate testing (`PiAgentRuntime.swift`, `PiExtensionSource.swift`,
  `AgentModelManifest.swift`, `AgentUsageScanner.swift`, `AgentAuthFlow.swift`).
- The iPhone and iPad conversation's layout: folded prompts, a finished turn's work behind
  one line, and steps gathered into summaries (`AgentTranscript.swift`,
  `TranscriptCells.swift`, `StepLineView.swift`).
- Resuming a list of threads from a cursor, with only the rows that changed and everything
  again when the cursor is unknown (`ProjectSync.swift`, `ProjectSyncLog.swift`).
- Filling a new worktree by cloning a finished checkout and rewriting its Git index for the
  copy, and fetching a base's remote branch in the background at most every so often
  (`PreparedWorktrees.swift`, `GitIndex.swift`, `ProjectLaneDrift.swift`).

Source: https://github.com/pingdotgg/t3code
Reference revision: `e5909e53c32a9d5b51caf6352d1f17fd73e86db7` (Antigravity ports:
`2ec1392f1a96e0b652fb5ab7b2dad52cd4443443`; provider ports: `08adf303c1f713038453303d81b86d58379bbb02`;
project threads: `111110658a40ece0694121e4a67208e11aba13d5`; worktrees:
`fbde19922a9ba38b6778c049840cf885fe0bce80`; mobile conversation:
`35ab40119dc31143b1149526599b1410cb2a961e`)

MIT License

Copyright (c) 2026 T3 Tools Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Orca

Tab's Annotate tools for browser panes follow the design of Orca's Design Mode: the
context read of an element and its size limits, the secret and generated-class patterns,
the reading of React source data, and the layout of notes sent to an agent
(`BrowserAnnotateScripts.swift`, `BrowserAnnotation.swift`).

Worktrees prepared ahead of time and claimed by moving them into place, and checking out
with several workers, follow Orca's worktree preparation (`PreparedWorktrees.swift`,
`GitCommand.swift`). Refusing an agent a worktree whose base is far behind its remote, with a
way to insist, follows Orca's dispatch check (`ProjectLaneDrift.swift`). Tasks that wait for
others and are handed what those found, without the coordinator in between, follow Orca's
orchestration (`QueuedThreads.swift`).

Source: https://github.com/stablyai/orca
Reference revision: `d073d3c16d9fa4ca238c6536ba9437da78e94c44` (worktrees:
`249081ae019028fb93211fdf09db3c74e1e26473`; stale bases and
orchestration: `1b7f5b2cac82ac9db13caf262c8fae0be1a39074`)

MIT License

Copyright (c) 2026 Lovecast Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## @hugocxl/icons

Tab's AI provider logos and file-type icons, on the Mac and on iPhone and iPad, come from @hugocxl/icons, the
`Icons` library of the hugocxl/icons Swift package: https://github.com/hugocxl/icons.
The set adapts `@pierre/icons`, Pierre's file icons, Simple Icons, LobeHub Icons
and Devicon; its `NOTICE` and `THIRD_PARTY_LICENSES.md` ship inside the package's
resource bundle.

## herdr

Agent detection manifests and region extraction are adapted from herdr.

Source: https://github.com/herdrdev/herdr
The Apache 2.0 license and attribution are bundled as
`Sources/TabServer/Resources/Detection/LICENSE-herdr` and `THIRD_PARTY.md`.

## serve-sim

Simulator panes call Xcode's simulator frameworks the way serve-sim does. Tab
follows its notes on the Indigo HID hardware button codes and targets. No
serve-sim code is included.

Source: https://github.com/EvanBacon/serve-sim (Apache 2.0)

## Android Emulator control protocol

Simulator panes talk to Android emulators over the emulator's gRPC control
protocol from the Android Open Source Project, implemented in Swift. No AOSP
code is included.

Source: https://android.googlesource.com/platform/external/qemu (Apache 2.0)

## Cuelume

Tab's notification sounds are synthesized natively from the recipes of
cuelume's bubble family: their tones, pitch slides, noise pops, envelopes and
variation.

Source: https://github.com/danielwh2/cuelume

MIT License

Copyright (c) 2026 Daniel Belyi

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Tab for iPhone and iPad

- Terminal themes in `shared/Sources/TabCommon/Resources/Themes` are the
  Mac app's, whose sources are listed above.
- AI provider logos and file-type icons come from @hugocxl/icons, as in the
  Mac app (see above); every other glyph is an SF Symbol.
