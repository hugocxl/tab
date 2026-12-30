# Changelog

Every version of Tab, newest first. The app shows this file in Settings →
Changelog.

## 0.244.1 - 2026-12-30

### Changed

- Conversations on iPhone and iPad read like a chat, and menus are shorter and always show their names.

## 0.244.0 - 2026-12-30

### Added

- Project threads can follow one another, pass your checks and merge on their own, and projects run much faster.

## 0.243.0 - 2026-12-29

### Added

- Project agents get told when long commands end, finished threads close, and merges keep your unrelated edits.

## 0.242.3 - 2026-12-29

### Changed

- Themes in Settings says when a fixed color scheme stops Tab from following the system, with a button to follow it again.

## 0.242.2 - 2026-12-29

### Changed

- A project's threads show what each one is doing, the agents and commands it runs, and its model by name.

## 0.242.1 - 2026-12-27

### Fixed

- Returning to a project now shows its threads pane immediately instead of saying no project is open.

## 0.242.0 - 2026-12-26

### Added

- Browser panes gain device sizes, per-site zoom, a downloads shelf, history, reopening and Memory Saver.

## 0.241.0 - 2026-12-26

### Added

- Annotate web pages in a browser pane with notes and drawings, then hand them to an agent.

## 0.240.0 - 2026-12-26

### Changed

- A project's threads stay open in their own pane beside the main conversation, and ⌘E no longer leaves the project.

## 0.239.2 - 2026-12-26

### Fixed

- Closing a worktree whose folder was deleted outside Tab now clears its card.

## 0.239.1 - 2026-12-24

### Fixed

- Releases no longer fail on the agent skill's pane placement wording.

## 0.239.0 - 2026-12-24

### Changed

- Quick Rail is now glass and works on hover, showing your tabs as the sidebar does and each tab's panes live beside them.

## 0.238.2 - 2026-12-24

### Changed

- Agents compose pane layouts by content and window size, with whole-edge docking and share controls.

## 0.238.1 - 2026-12-24

### Fixed

- Remote browser panes load local dev servers without host blocks, and agents track your active device.

## 0.238.0 - 2026-12-24

### Added

- Quick Rail puts your tabs on every screen's edge, with a floating agent chat and screenshots for agents.

## 0.237.4 - 2026-12-22

### Fixed

- Permission regression test now sends valid JSON for protected-path bash commands.

## 0.237.3 - 2026-12-22

### Fixed

- Full access now approves all agent tool calls without prompting for protected paths or unsandboxed commands.

## 0.237.2 - 2026-12-22

### Fixed

- Releases no longer fail when a busy build machine is slow to stop an agent during tests.

## 0.237.1 - 2026-12-21

### Fixed

- Themes picked in the command palette or Settings apply again, including with a fixed Light or Dark appearance.

## 0.237.0 - 2026-12-21

### Changed

- The iPhone and iPad app switches between its tabs instantly, as iOS does.

## 0.236.0 - 2026-12-21

### Changed

- The website pictures show the app as it is today, on the pink gradient in light and the blue one in dark.

## 0.235.4 - 2026-12-21

### Fixed

- Agent commands that outlive their agent no longer keep a CPU core busy.

## 0.235.3 - 2026-12-21

### Fixed

- The agent guide describes the manual Mac release instead of the push-triggered workflow.

## 0.235.2 - 2026-12-21

### Fixed

- Releases build again with any Zig 0.17 patch release, so the latest changes ship.

## 0.235.1 - 2026-12-20

### Changed

- The sidebars' buttons sit on Liquid Glass capsules.

## 0.235.0 - 2026-12-18

### Changed

- Agent notices and agents sit at the end of the conversation in bordered boxes, with agent steps opening in place.

## 0.234.15 - 2026-12-17

### Fixed

- Re-selecting an agent's current Ask mode keeps its session grants instead of clearing them.

## 0.234.14 - 2026-12-17

### Fixed

- Server IPC, tunnels, mobile access, SSH targets and sockets now enforce strict authorization and limits.

## 0.234.13 - 2026-12-17

### Fixed

- Browser panes, proxies and agent link icons now block SSRF, unsafe links, spoofed logs and silent downloads.

## 0.234.12 - 2026-12-17

### Fixed

- Terminal links, OSC 52 clipboard writes, PR links and app socket actions now verify targets and callers.

## 0.234.11 - 2026-12-17

### Fixed

- Plugins, updater staging and backup restores now verify signatures, paths and execution settings.

## 0.234.10 - 2026-12-17

### Fixed

- Agent runtimes now enforce protected paths, caller identity, permission ceilings and safe document parsing.

## 0.234.9 - 2026-12-17

### Fixed

- Server Git, file, project, simulator and archive handlers now block command injection and path escapes.

## 0.234.8 - 2026-12-17

### Fixed

- The iOS app now binds approval notifications, restricts link schemes, guards clipboard writes and hardens local data.

## 0.234.7 - 2026-12-17

### Fixed

- Shared protocol validation now tightens protected paths, screen bounds, sockets and simulator inputs.

## 0.234.6 - 2026-12-17

### Fixed

- Release workflows, plugin downloads, build scripts and the website now enforce stricter integrity checks.

## 0.234.5 - 2026-12-17

### Fixed

- Link icons in agent replies come from each site itself, so Google no longer sees the domains you link to.

## 0.234.4 - 2026-12-17

### Fixed

- Agents from the ACP registry install only when their download comes with a checksum that matches.

## 0.234.3 - 2026-12-17

### Fixed

- Provider updates keep their locks in your own private temporary folder instead of a shared one in /tmp.

## 0.234.2 - 2026-12-17

### Fixed

- Mobile access hides this Mac's name and version until a phone signs in, and stalled connections can't lock it out.

## 0.234.1 - 2026-12-17

### Changed

- Replies from agents an agent started reach it marked as their output, not as your instructions.

## 0.234.0 - 2026-12-17

### Changed

- The effort menu offers only the levels a model takes, and the chip shows the effort capitalized.

## 0.233.0 - 2026-12-17

### Added

- Agent panes choose permissions in the model menu, and new conversations ask before edits and commands.

## 0.232.0 - 2026-12-17

### Changed

- A repository's own open and close commands run only once you turn them on in Settings › Repositories.

## 0.231.0 - 2026-12-17

### Changed

- Glass mode uses plain sidebar vibrancy tinted by the theme, and glass panes stay square in compact mode.

## 0.230.0 - 2026-12-16

### Added

- Agents can list configured hosts, find tabs and panes across remote Macs, and target servers by name or ID with the CLI.

## 0.229.0 - 2026-12-16

### Added

- Replies on iPhone and iPad end with how long they took, when they finished and a copy button, as on the Mac.

## 0.228.3 - 2026-12-16

### Fixed

- The project sidebar's labels stay readable after switching between light and dark.

## 0.228.2 - 2026-12-16

### Fixed

- Compact panes keep the usual gutter beside the sidebars, with the hairline at the panes' edge.

## 0.228.1 - 2026-12-16

### Fixed

- Releases no longer stall on two timing-sensitive agent status checks.

## 0.228.0 - 2026-12-16

### Changed

- Clicking anywhere on a project's card opens the project, never one of its threads.

## 0.227.0 - 2026-12-16

### Changed

- Agent conversations on iPhone and iPad match the Mac's event rows, inline code and composer.

## 0.226.0 - 2026-12-16

### Changed

- The iPhone and iPad lists leave out a Mac with nothing to show, as the Mac sidebar does.

## 0.225.0 - 2026-12-16

### Changed

- Project cards on iPhone and iPad list their threads at work under the project, as on the Mac.

## 0.224.2 - 2026-12-16

### Changed

- The iPhone and iPad app fades between its tabs and screens instead of cutting.

## 0.224.1 - 2026-12-16

### Fixed

- Simulator panes on iPhone and iPad fill the pane again, with their controls at the bottom.

## 0.224.0 - 2026-12-16

### Changed

- Running agents, tasks, queued prompts and questions show at the end of the conversation instead of over the composer.

## 0.223.0 - 2026-12-16

### Added

- A Pane style setting shows panes as floating cards or joined edge to edge.

## 0.222.0 - 2026-12-16

### Added

- Sidebar cards can copy their tab or project ID from their menu.

## 0.221.0 - 2026-12-16

### Changed

- In dark themes, panes sit darker than the sidebars around them.

## 0.220.0 - 2026-12-16

### Changed

- The project sidebar is wider, groups threads with fuller rows and opens them in place.

## 0.219.2 - 2026-12-16

### Changed

- Every shortcut and palette command works in a project, opening tabs, panes, files and Git in Home.

## 0.219.1 - 2026-12-16

### Changed

- The AI usage card in the sidebar stays open until you close it, across sidebar collapses and relaunches.

## 0.219.0 - 2026-12-15

### Changed

- Agent conversations go back to their earlier, airier line spacing.

## 0.218.0 - 2026-12-14

### Added

- Project threads can open in their own sidebar worktree tabs on request, with remote panes and safer cleanup.

## 0.217.0 - 2026-12-14

### Added

- Projects automatically roll over full coordinators after saving memory and improve routing, memory and typing.

## 0.216.0 - 2026-12-14

### Added

- The iPhone app gains Repositories and Projects tabs, project threads, source control, files and richer panes.

## 0.215.0 - 2026-12-12

### Added

- Projects gain memory and thread commands, lane diffs, routing settings and more reliable failover and merges.

## 0.214.3 - 2026-12-11

### Changed

- Agent reports, finished background agents and resumed turns show as cards in the agent pane on Mac and iOS.

## 0.214.2 - 2026-12-11

### Fixed

- A project's settings panel no longer reloads endlessly, so its choices stick and its spinner stops.

## 0.214.1 - 2026-12-11

### Fixed

- Agent panes stream replies across providers, worktrees, reconnects and iOS instead of rendering all at once.

## 0.214.0 - 2026-12-11

### Added

- Projects link any number of repositories and give each thread a lane of worktrees that it merges and cleans up.

## 0.213.3 - 2026-12-11

### Fixed

- Releases no longer fail on a project failover check that timed out on slower build machines.

## 0.213.2 - 2026-12-11

### Fixed

- Agents no longer fail every message with “Agent submission timed out” when simulator tools hang.

## 0.213.1 - 2026-12-11

### Changed

- The website shows Tab on its own wallpaper, in light and dark, with fewer cards and more room.

## 0.213.0 - 2026-12-11

### Added

- Projects dynamically route threads across providers with rate-limit failover, fan-in groups and worktrees.

## 0.212.0 - 2026-12-10

### Added

- A project's sidebar card lists its working and waiting threads, and clicking one opens it.

## 0.211.1 - 2026-12-10

### Fixed

- Clicking a thread on a project's sidebar card no longer shows a "pane does not exist" error.

## 0.211.0 - 2026-12-10

### Added

- Project threads can run on Auto, where the coordinator picks the provider, model and effort for each task.

## 0.210.0 - 2026-12-10

### Changed

- A project's Context and Settings tabs are now one Project tab.

## 0.209.0 - 2026-12-10

### Changed

- Agent conversations use the composer's line height.

## 0.208.0 - 2026-12-10

### Changed

- The agent composer writes in the conversation's font weight.

## 0.207.2 - 2026-12-10

### Fixed

- Agent notices line up with tool rows and part paragraphs by short gaps; reply buttons sit evenly.

## 0.207.1 - 2026-12-10

### Changed

- The website is easier for search engines and AI assistants to read.

## 0.207.0 - 2026-12-10

### Removed

- Tab, its server and the iPhone and iPad app all speak one new protocol version and drop support for older builds.

## 0.206.0 - 2026-12-10

### Changed

- The website has a new look, in light and dark.

## 0.205.1 - 2026-12-10

### Changed

- The iPhone and iPad model picker lists each agent account on the Mac with its accent color and sign-in.

## 0.205.0 - 2026-12-09

### Removed

- Tab no longer reads settings and data saved before version 0.200.

## 0.204.1 - 2026-12-09

### Fixed

- Tab opens again with settings, repositories, tabs and conversations saved before version 0.200.

## 0.204.0 - 2026-12-09

### Changed

- Tab builds against the latest compatible icons release.

## 0.203.0 - 2026-12-09

### Removed

- Tab no longer carries over plugin settings and installs from the QuickShot name.

## 0.202.0 - 2026-12-09

### Changed

- The QuickShot plugin is now called Snapshot, and existing installs keep it with their settings.

## 0.201.0 - 2026-12-09

### Changed

- The Mac agent guide explains why Tab for Mac keeps its original bundle ID.

## 0.200.2 - 2026-12-09

### Fixed

- Agent conversations ship with their new regular-weight text.

## 0.200.1 - 2026-12-09

### Changed

- Agent conversations use a regular font weight instead of light, so text is easier to read.

## 0.200.0 - 2026-12-09

### Changed

- Folders Tab works in are now called repositories, and projects are the folders with a coordinator agent.

## 0.199.1 - 2026-12-09

### Fixed

- New agent panes show the model and account they'll use, and a new model starts at its default effort.

## 0.199.0 - 2026-12-09

### Added

- Pi provider support, compatibility manifest, structured text drafting, local usage scanner and Keychain secrets.

## 0.198.3 - 2026-12-09

### Changed

- OpenCode uses its native HTTP and SSE server for shared sessions, variants, steering, rewind and forks.

## 0.198.2 - 2026-12-09

### Changed

- Claude Code supports task lists, live bash output, memory rollback, workflows, skills and MCP elicitations.

## 0.198.1 - 2026-12-09

### Changed

- Codex streams subagents, manages background terminals, supports reset credits and in-app sign-in.

## 0.198.0 - 2026-12-09

### Added

- ACP registry discovery and installation, per-agent ACP adapters, MCP transport and Vercel fx support.

## 0.197.2 - 2026-12-08

### Changed

- Agent handoffs, provider updates, status checks, wire logs and document attachments are more reliable.

## 0.197.1 - 2026-12-08

### Changed

- Codex conversations rewind and fork mid-thread, support Auto review, and report usage and retries accurately.

## 0.197.0 - 2026-12-08

### Added

- Agents speaking ACP version 2 work in Tab, with client file and command support and Antigravity improvements.

## 0.196.6 - 2026-12-08

### Fixed

- Tab opens in your theme instead of switching to it a moment after launch.

## 0.196.5 - 2026-12-08

### Changed

- Claude Code probes, token usage, live limits, steering and failure messages are more accurate.

## 0.196.4 - 2026-12-08

### Fixed

- A click anywhere on a question's option chooses it, not only in a thin band through its middle.

## 0.196.3 - 2026-12-08

### Changed

- Kiro runs on its V3 engine with its own models, reasoning levels, steering, compaction, forks and subagents.

## 0.196.2 - 2026-12-08

### Fixed

- Return confirms a destructive confirmation, such as closing a worktree, and Escape still cancels.

## 0.196.1 - 2026-12-08

### Fixed

- Agent links to files outside the project, such as Antigravity's notes, open in Tab from any Mac.

## 0.196.0 - 2026-12-08

### Changed

- Antigravity's session and background-run file locations come from one place in the server.

## 0.195.0 - 2026-12-08

### Added

- Antigravity providers choose how they sign in: your Google account, a Gemini API key or an Agent Platform API key.

## 0.194.10 - 2026-12-08

### Fixed

- A spent Antigravity limit stops only the models it meters, Gemini or Claude and GPT.

## 0.194.9 - 2026-12-08

### Fixed

- Antigravity takes a model ID with its thinking level, and models without levels no longer offer the current model's.

## 0.194.8 - 2026-12-08

### Fixed

- Listing Antigravity's models no longer leaves an empty conversation in its history for each project.

## 0.194.7 - 2026-12-08

### Fixed

- Signing in to Antigravity in a terminal clears its signed-out state in Tab right away.

## 0.194.6 - 2026-12-08

### Fixed

- An Antigravity sign-in that fails for a missing subscription or a crash says so instead of reading as signed out.

## 0.194.5 - 2026-12-08

### Fixed

- Updating Antigravity from Tab removes the older versions it installed instead of keeping each one.

## 0.194.4 - 2026-12-08

### Fixed

- Tab offers agy update only for Google's own Antigravity install, and updates the one it installed itself.

## 0.194.3 - 2026-12-08

### Fixed

- Antigravity no longer updates itself under a running conversation.

## 0.194.2 - 2026-12-08

### Fixed

- A Google API key or Cloud project from your shell no longer replaces your Google sign-in in Antigravity.

## 0.194.1 - 2026-12-08

### Fixed

- Reading Antigravity limits no longer adds an empty conversation to its history each time.

## 0.194.0 - 2026-12-08

### Added

- Antigravity's subagents and swarm workers show with their steps beside the conversation, and the turn waits for them.

## 0.193.16 - 2026-12-08

### Fixed

- An Antigravity conversation's first message waits briefly for the MCP servers agy starts, so their tools are there.

## 0.193.15 - 2026-12-08

### Changed

- Antigravity turns report the model agy actually ran, such as the one an Orchestrator model chose.

## 0.193.14 - 2026-12-08

### Fixed

- Edit from Here keeps an ACP agent and the dev servers it started running, in a new session.

## 0.193.13 - 2026-12-08

### Fixed

- Commands Antigravity runs keep the Mac's temporary folder instead of one Tab deletes when the agent stops.

## 0.193.12 - 2026-12-08

### Fixed

- An Antigravity turn's input token count includes the tokens it read from its cache.

## 0.193.11 - 2026-12-08

### Fixed

- Antigravity no longer runs slash commands quoted in the conversation it takes over.

## 0.193.10 - 2026-12-08

### Fixed

- Antigravity's proxied MCP calls show the tool they call, and its web searches list the sources they cite.

## 0.193.9 - 2026-12-08

### Fixed

- An ACP agent's reply keeps its code blocks whole when a running tool reports progress mid-sentence.

## 0.193.8 - 2026-12-08

### Fixed

- Antigravity's step checklist fills the plan instead of showing as raw tool rows.

## 0.193.7 - 2026-12-08

### Fixed

- A failed Antigravity edit shows the tool's error instead of a diff it never made.

## 0.193.6 - 2026-12-08

### Fixed

- Antigravity answers a steer in a message of its own, and a slow reply it starts by itself stays in one turn.

## 0.193.5 - 2026-12-08

### Fixed

- An Antigravity turn that finished or failed without answering its prompt ends after 15 quiet minutes instead of an hour.

## 0.193.4 - 2026-12-08

### Fixed

- Antigravity's quota, service and model errors fail the turn with their reset time instead of passing as a reply.

## 0.193.3 - 2026-12-08

### Fixed

- An ACP agent's turn survives the Mac sleeping, and steering it no longer puts off the stall limit.

## 0.193.2 - 2026-12-08

### Fixed

- A question an agent asks after its prompt answered stays open until you answer, instead of expiring in ten seconds.

## 0.193.1 - 2026-12-08

### Fixed

- Antigravity's hidden upstream errors are found again, as Tab reads its session logs where agy 1.5 writes them.

## 0.193.0 - 2026-12-08

### Added

- An Antigravity pane shows the goal a /goal prompt sets while that prompt runs.

## 0.192.5 - 2026-12-08

### Fixed

- A new Antigravity pane accepts agy's slash commands in its first message.

## 0.192.4 - 2026-12-08

### Fixed

- Antigravity questions keep their order, take an Other answer in place and no longer refuse forms of seven or more.

## 0.192.3 - 2026-12-08

### Fixed

- A new Antigravity pane offers agy's slash commands before the first turn, without a discovery warning.

## 0.192.2 - 2026-12-08

### Fixed

- The Antigravity skill menu lists the skills agy loads, including linked folders, skill lists and plugins.

## 0.192.1 - 2026-12-08

### Fixed

- The right sidebar explains why a panel is empty, such as Source Control in Home or outside a Git repository.

## 0.190.1 - 2026-12-08

### Fixed

- Checking for updates always says what it found instead of the update notice disappearing.

## 0.188.0 - 2026-12-08

### Added

- Coordinated projects with a coordinator agent, threads, shared context and memory.

## 0.187.0 - 2026-12-08

### Changed

- Agents keep helper work in their own subagents and open agent panes only when you'll want to see or talk to them.

## 0.186.0 - 2026-12-08

### Changed

- Tab and its website build against the latest icons, design and vectors releases.

## 0.185.2 - 2026-12-07

### Fixed

- A message you send stays at the top of the agent conversation instead of jumping back once the agent starts working.

## 0.185.1 - 2026-12-07

### Fixed

- The server no longer crashes over and over when an Antigravity or other ACP agent names its conversation.

## 0.185.0 - 2026-12-05

### Changed

- Claude Code no longer inherits API keys from your shell, so your subscription is used unless the provider sets a key.

## 0.184.1 - 2026-12-05

### Changed

- Adding a provider ends with its status and sign-in, checks a custom command first, and masks saved keys.

## 0.184.0 - 2026-12-05

### Added

- The sidebar and the agent list of the command line show why an agent wants you, until you have looked.

## 0.183.0 - 2026-12-05

### Changed

- Agent behaviour is checked against replayed Claude, Codex and ACP sessions before each release.

## 0.182.1 - 2026-12-05

### Changed

- Agents ask before risky actions, explain failures, stop cleanly and never lose a conversation to a bad save.

## 0.182.0 - 2026-12-04

### Changed

- The iPhone and iPad app is set up in App Store Connect as Tab: ADE.

## 0.181.0 - 2026-12-04

### Changed

- Continuous integration follows the latest shared workflows.

## 0.180.0 - 2026-12-04

### Changed

- The iPhone and iPad app uses the com.hugocxl.tab identifier.

## 0.179.0 - 2026-12-04

### Changed

- Every push to main ships as a new release.

## 0.178.0 - 2026-12-03

### Changed

- The website has the new dark look of @hugocxl/design.

## 0.177.0 - 2026-12-03

### Changed

- Tab is back to its previous app icon, the white ghost on black.

## 0.176.1 - 2026-12-03

### Fixed

- The Mac app builds again with Tab's new icon artwork.

## 0.176.0 - 2026-12-03

### Changed

- Tab has a new app icon on Mac, iPhone and iPad.

## 0.175.6 - 2026-12-03

### Changed

- Agent replies on iPhone and iPad show code blocks, tables, quotes, folds, task lists, plans and todo lists properly.

## 0.175.5 - 2026-12-03

### Fixed

- The iOS app keeps slow connections, holds them through a brief absence and sends messages typed while reconnecting.

## 0.175.4 - 2026-12-03

### Fixed

- Copy buttons on the website sit above code blocks instead of covering them.

## 0.175.3 - 2026-12-03

### Fixed

- Tab resolves its icons from the new hugocxl/icons package at version 1.0.0.

## 0.175.2 - 2026-12-03

### Fixed

- Inline code on the website shows in the monospace font.

## 0.175.1 - 2026-12-03

### Changed

- Tab gets its icons from the new hugocxl/icons package and its build pipeline from hugocxl/workflows.

## 0.175.0 - 2026-12-03

### Changed

- The Tab website now uses the @hugocxl/design system with the system font, and no longer loads custom fonts or sounds.

## 0.174.1 - 2026-12-02

### Fixed

- Tab's own test run no longer hangs now and then while checking app updates.

## 0.174.0 - 2026-12-02

### Added

- Assistants outside Tab can start, read and message its agents through the tab mcp server.

## 0.173.0 - 2026-12-02

### Added

- Prompt links like tab://new?prompt= open a new agent with the prompt as a draft, never sending it.

## 0.172.0 - 2026-12-02

### Added

- Worktree prune removes worktrees whose work is merged or untouched for a while, keeping any with changes.

## 0.171.0 - 2026-12-02

### Added

- New agents can compare providers, sending one prompt to each in a worktree of its own with --compare.

## 0.170.0 - 2026-12-02

### Added

- Automations send a prompt to a new agent in a project hourly, daily, on weekdays or weekly.

## 0.169.0 - 2026-12-02

### Added

- Agents can post a one-line status with tab agent status, shown beside their title in the sidebar and on iPhone.

## 0.168.0 - 2026-12-02

### Added

- New worktrees can start with instant copy-on-write clones of folders like node_modules from the project.

## 0.167.0 - 2026-12-02

### Added

- Source Control drafts commit messages and pull requests with your agent, and can push and open the pull request.

## 0.166.0 - 2026-12-02

### Added

- Paired iPhones and iPads get a push when an agent needs you, fails or finishes and nobody reads it on the Mac.

## 0.165.0 - 2026-12-02

### Added

- Needs You lists every agent waiting on you at the top of the command palette, and ⌘⇧U jumps to the next one.

## 0.164.0 - 2026-12-02

### Changed

- The Tab app icon now sets the mascot on a near-black grayscale gradient for better contrast.

## 0.159.0 - 2026-12-02

### Changed

- Releases are signed with the new Developer ID certificate and notarized with the team API key.

## 0.157.0 - 2026-12-02

### Changed

- Project headers in the sidebar now sit in a rounded box with a subtle background and border.

## 0.156.1 - 2026-12-02

### Changed

- App updates are safer and quieter, with resumable downloads, stricter checks, and status that matches what happens.

## 0.156.0 - 2026-12-02

### Added

- Auto-Resume on an agent's usage-limit card lets that conversation continue by itself whenever its limit resets.

## 0.155.8 - 2026-12-02

### Fixed

- AI usage accounts and limits now keep the same order in the sidebar card and panel instead of moving as usage changes.

## 0.155.7 - 2026-12-02

### Fixed

- Agent panes opened with tab pane new agent --worktree now show their conversation instead of an error.

## 0.155.6 - 2026-12-02

### Changed

- Leaving the iOS app no longer holds back a message or tab change that is still on its way to the Mac.

## 0.155.5 - 2026-12-02

### Fixed

- After a reconnect, iOS agent panes load their models and stalled terminals attach again.

## 0.155.4 - 2026-12-02

### Fixed

- The iOS app backs off when a Mac keeps dropping it right after connecting, and shows why.

## 0.155.3 - 2026-12-02

### Changed

- The iOS app drops a stale connection attempt when the network changes and starts fresh on return.

## 0.155.2 - 2026-12-02

### Fixed

- The iOS app closes connections a Mac answers unexpectedly and names an incompatible Mac over a timeout.

## 0.155.1 - 2026-12-02

### Fixed

- The iOS app reconnects at once after a dropped connection and resends an interrupted message.

## 0.155.0 - 2026-11-30

### Added

- Cmd+Enter in an agent pane sends the next pending queued message in entering order.

## 0.154.0 - 2026-11-30

### Changed

- Move the website to the 0.3 design system, with the new icon nav bar and hero.

## 0.153.2 - 2026-11-29

### Changed

- Agent reliability with restart-safe scheduled retries, idle process reaping, sleep prevention, and iOS resume.

## 0.153.1 - 2026-11-29

### Changed

- Agent questions now appear one per step with Back, Next, step dots and a sliding transition.

## 0.153.0 - 2026-11-29

### Changed

- Tab now requires macOS 27 and iOS 27.

## 0.152.2 - 2026-11-29

### Fixed

- Tab for iPhone and iPad no longer crashes on launch when applying the initial theme.

## 0.152.1 - 2026-11-28

### Fixed

- Tab's server never starts from an ssh login, so agents stay signed in after an update.

## 0.152.0 - 2026-11-28

### Changed

- Tab for iPhone and iPad now uses the Mac app's icons and theme colors, shared between both apps.

## 0.151.2 - 2026-11-28

### Changed

- Agent panes now support one-click response replies, Finder attachment drags, and full-stash swaps.

## 0.151.1 - 2026-11-28

### Changed

- Voice dictation now uses macOS 26 Apple Speech SpeechAnalyzer on-device when available.

## 0.151.0 - 2026-11-28

### Added

- Antigravity and ACP conversations now support Edit from Here by rewinding and handing off the kept history.

## 0.150.2 - 2026-11-28

### Fixed

- Antigravity now surfaces silent upstream API errors, rate limits, and verification links when a turn ends.

## 0.150.1 - 2026-11-28

### Changed

- Antigravity 1.5+ now supports mid-turn steering, native audio attachments, and live unified diff previews.

## 0.150.0 - 2026-11-28

### Added

- ACP agents now support question forms, Antigravity native Auto mode, and security warnings on always-allow approvals.

## 0.149.0 - 2026-11-28

### Added

- The left-sidebar AI usage card now shows the same pace indicator on its bars as the right-sidebar panel.

## 0.148.4 - 2026-11-28

### Changed

- App updates now install automatically when idle and restart the server while keeping open terminals.

## 0.148.3 - 2026-11-28

### Changed

- Redesigned the agent question form with clickable option cards, headers, Recommended badges, and progress footer.

## 0.148.2 - 2026-11-28

### Changed

- Sidebar loading spinners are now gray, and subtask rows show colored agent, tool, and script icons.

## 0.148.1 - 2026-11-28

### Fixed

- Agent model detection waits longer for slow CLIs, reuses recent catalogs in new projects, and retries promptly.

## 0.148.0 - 2026-11-28

### Removed

- The AI usage plugin no longer wraps its sidebar panel in a glass card container.

## 0.147.1 - 2026-11-28

### Changed

- Command palette chips now share a consistent glass capsule style across modes, breadcrumbs, toggles, and actions.

## 0.147.0 - 2026-11-28

### Added

- Agents can list your providers, accounts and their usage, and start agents on another provider or account.

## 0.146.3 - 2026-11-28

### Changed

- Let agents drive Tab's browser without naming it, including cross-origin frames, uploads, popups and batches.

## 0.146.2 - 2026-11-28

### Changed

- The agent model picker marks the provider's logo with its account color.

## 0.146.1 - 2026-11-28

### Changed

- The agent model picker shows the provider's logo and joins the context meter in one split capsule.

## 0.146.0 - 2026-11-28

### Changed

- The new worktree screen shows a gray system loading spinner.

## 0.145.0 - 2026-11-27

### Changed

- The Mac and iOS apps now build on one shared package, so the iPhone and iPad app always speaks the current protocol.

## 0.144.0 - 2026-11-27

### Changed

- Tab for iPhone and iPad is now open source and lives beside the Mac app in this repository.

## 0.143.0 - 2026-11-27

### Added

- Privacy settings show what macOS allows programs in Tab, with buttons to grant access and a Full Disk Access check.

## 0.142.0 - 2026-11-26

### Changed

- Use @hugocxl/icons for AI provider logos and file type icons, keeping SF Symbols for everything else.

## 0.141.5 - 2026-11-26

### Fixed

- Show Claude usage when Claude Code is slow to answer, and keep the last reading instead of an error.

## 0.141.4 - 2026-11-26

### Changed

- Line up sidebar card rows with type icons on the left and status on the right, and widen background task rows.

## 0.141.3 - 2026-11-26

### Fixed

- Find Homebrew and version-manager tools before macOS's built-in ones in agents, so git hooks run the right Python.

## 0.141.2 - 2026-11-26

### Fixed

- Publish releases again by steadying the tab switching tests that failed at random.

## 0.141.0 - 2026-11-26

### Removed

- Remove the Migrate from another terminal option from Settings › Agents.

## 0.140.8 - 2026-11-26

### Changed

- Show thicker usage bars and each provider's session limit beside its weekly limit in the sidebar usage summary.

## 0.140.7 - 2026-11-26

### Fixed

- Keep the exact quotes agents fill into browser fields when macOS smart quotes are on.

## 0.140.6 - 2026-11-26

### Fixed

- Show image files as pictures when opened in an editor pane, including files on another computer.

## 0.140.5 - 2026-11-26

### Fixed

- Show Claude models with their version and real model ID in Settings and the model menu.

## 0.140.4 - 2026-11-26

### Fixed

- Refresh stale cached agent model menus automatically and honor Refresh models while another provider is loading.

## 0.140.3 - 2026-11-25

### Changed

- Rank search results by best match so exact file names come first.

## 0.140.2 - 2026-11-25

### Changed

- Keep agents working through server restarts, continuing each interrupted turn when the server starts again.

## 0.140.1 - 2026-11-25

### Fixed

- Show each provider's logo and color dot in the agent model menu on macOS 27.

## 0.140.0 - 2026-11-25

### Changed

- Use SF Symbols for every icon in the app.

## 0.139.0 - 2026-11-25

### Changed

- Set worktree locations, default branches and open and close commands in your and each project's settings.

## 0.138.2 - 2026-11-25

### Fixed

- Show browser address suggestions under the address bar when opening a new browser pane.

## 0.138.1 - 2026-11-25

### Changed

- Let agents drive browser and simulator panes with element refs, real input and settle diffs.

## 0.138.0 - 2026-11-25

### Added

- Mark a remote server as SSH Only to open SSH terminals on a computer without Tab, such as an Intel Mac.
- Tell agents which of your computers they run on, where you sit, and how to reach and pick among your other
  servers.

## 0.137.6 - 2026-11-25

### Changed

- Round every agent composer button fully and make Send stand out in the accent color.

## 0.137.5 - 2026-11-25

### Changed

- Open the Source Control and Git Graph panels much faster when switching tabs.

## 0.137.4 - 2026-11-25

### Fixed

- Copy agent providers to remote Macs using their own PATH, finish saves and checks, and avoid duplicate account IDs.

## 0.137.3 - 2026-11-25

### Changed

- Manage each computer's agent providers in Settings, copy this Mac's to a remote, and see missing CLIs.

## 0.137.2 - 2026-11-25

### Changed

- Give every sidebar glass card the same slightly rounder corners.

## 0.137.1 - 2026-11-25

### Changed

- Give the agent composer's controls one style on glass, and show one action at a time: send, stop or dictate.

## 0.137.0 - 2026-11-24

### Added

- Let agents start agents that report back when done, never get more access, and stop together.

## 0.136.0 - 2026-11-24

### Changed

- Show only the agent providers you add, with a guided setup form that keeps several accounts apart.

## 0.135.2 - 2026-11-24

### Changed

- Show an icon placeholder card in empty right sidebar sections, such as Source Control outside a repository.

## 0.135.1 - 2026-11-24

### Changed

- Show background agents in sidebar cards as nested rows with a background and a connector line.

## 0.135.0 - 2026-11-24

### Changed

- Show every AI usage limit per provider card with reset and pace, and keep the panel steady across tabs.

## 0.134.2 - 2026-11-24

### Changed

- Make AI usage compact, with a panel footer filter and a translucent sidebar card that keeps the last tab visible.

## 0.134.1 - 2026-11-24

### Fixed

- Grant write permissions to the release workflow so releases publish reliably.

## 0.134.0 - 2026-11-24

### Changed

- Require explicit agent provider setup with per-provider Tab integration and automatic status checks.

## 0.133.0 - 2026-11-24

### Changed

- Show agent usage in a floating sidebar card.

## 0.132.3 - 2026-11-24

### Changed

- Agent usage is available from a floating card at the bottom of the sidebar.

## 0.132.2 - 2026-11-24

### Added

- The Usage panel shows plans, accounts and limits for supported agent providers, including separate sign-ins.
- Usage settings let you choose refresh timing, ordering, displayed figures and low-limit alerts.

## 0.132.1 - 2026-11-24

### Changed

- Standardize repository setup, worktree isolation, and shared workflows.

## 0.132.0 - 2026-11-24

### Changed

- Switching between tabs is instant even with dozens open: each tab keeps its panes ready while hidden, and the cards beside the one you're on, or under the pointer, get ready before you pick them.

### Fixed

- A terminal shown for the first time no longer starts at a placeholder size and redraws once its pane has its real size.

## 0.131.0 - 2026-11-23

### Added

- An agent conversation can switch to another provider partway through: after you confirm, your next message sends the new provider the whole conversation so far.

## 0.130.1 - 2026-11-23

### Fixed

- Tab builds again after a plugin update was merged incompletely.

## 0.130.0 - 2026-11-23

### Changed

- The Explorer's New File, New Folder and Collapse All buttons use clearer icons.

### Fixed

- Plugins installed for an older version of Tab are refreshed after an update instead of loading a mismatched build.

## 0.129.0 - 2026-11-23

### Changed

- The agent pane's model menu shows each provider's logo and puts reasoning effort in an Effort submenu that marks the model's default.

## 0.128.0 - 2026-11-23

### Added

- The QuickShot plugin captures the screen under your pointer from any app with both Command keys or your own shortcut, and copies the screenshot's path or image to the clipboard.
- Installed plugins with options show a Configure button in Settings › Plugins that opens their own settings page.

## 0.127.0 - 2026-11-23

### Changed

- Agent conversations no longer cut off their earliest messages: older messages load by themselves as you scroll up, however long the conversation grows.
- Long agent conversations stay smooth while a reply streams, since only the newest turns are laid out again.

### Fixed

- Older turns in a long agent conversation keep their folded work and file changes when they scroll out of the server's recent window.

## 0.126.0 - 2026-11-23

### Added

- The Git Graph plugin draws every branch's commits as a graph in the right sidebar, loading more history as you scroll, and lets you switch branches, check out, cherry-pick or revert a commit from its menu.

## 0.125.0 - 2026-11-23

### Added

- The AI Usage plugin shows how much of your Claude and Codex plan limits is left in the right sidebar, with each window's pace and time to reset.

## 0.124.0 - 2026-11-23

### Added

- Add Provider in Settings › Agents walks through the agent, a label, ID and accent color, then its config folder, sign-in method and launch arguments, so a second Claude or Codex account takes a minute to set up.
- A second Codex account can keep only its sign-in in a folder of its own, sharing conversations, skills and settings with your main Codex folder.
- A provider's page has a Sign In button that opens a terminal signed in to that provider's own folder.

### Changed

- The model menu marks a provider that can't run, such as a signed-out Codex, says why, offers to sign in, and keeps its models from being chosen; the composer warns when the chosen provider can't run.
- Settings › Integrations is now part of Settings › Agents, with terminal integration and migration under the providers.

## 0.123.0 - 2026-11-23

### Changed

- Streaming agent replies now fade newly arrived text in softly when Reduce Motion is off.
- Long streaming agent replies and code blocks parse, highlight, and measure only their growing tail so live responses stay smooth.

## 0.122.0 - 2026-11-23

### Added

- Settings › Plugins lets you install and uninstall optional right-sidebar plugins on demand, starting with Explorer and Diff View, without bundling their code in Tab when uninstalled.

### Changed

- No plugins are installed by default, and opening the right sidebar with no plugins installed offers a shortcut to Settings › Plugins.

## 0.121.1 - 2026-11-23

### Fixed

- Antigravity's reply after a long command or a scheduled wake it started now shows in the agent pane instead of being lost, and its turn stays open until that work finishes.

## 0.121.0 - 2026-11-23

### Added

- Settings › General includes an Updates section showing the current version, last check time, live update status, and toggles for automatic background downloads and automatic installation while Tab is hidden.
- Tab downloads updates in the background by default, pauses automatically on Low Data Mode or hotspot networks until back on an unconstrained connection, and resumes automatically.
- Ready updates that stay compatible with your running server can install and relaunch quietly while Tab is hidden without stealing focus, either automatically or on demand via Relaunch when Idle.
- The Command Palette offers contextual Download, Restart to Update, and Relaunch when Idle actions when an update is available or ready.

## 0.120.0 - 2026-11-23

### Changed

- The sidebar shows work in progress with a ring of fading ticks, like the system's loading spinner.

## 0.119.0 - 2026-11-23

### Changed

- Creating a new worktree navigates immediately to its tab and displays an animated loading view while Git sets it up.

## 0.118.0 - 2026-11-23

### Changed

- Dropping files or images anywhere on an agent pane attaches them and highlights the whole pane as the sole drop indicator.

## 0.117.0 - 2026-11-23

### Changed

- The Glass interface style is more translucent across the sidebar and panes, letting more of the desktop show through.

## 0.116.1 - 2026-11-23

### Fixed

- Agents open new panes side by side unless you ask for one below, above or on the left.

## 0.116.0 - 2026-11-23

### Added

- Agent panes can run Antigravity CLI, Google's coding agent for personal and Google AI accounts, with its Gemini models and their reasoning levels.
- Agent panes can also run Gemini CLI for Gemini Code Assist accounts, OpenCode, Grok and Kiro, and any other agent that speaks the Agent Client Protocol, added in Settings › Agents.
- Settings › Agents shows whether each provider is ready, needs attention or can't run, with its version, the latest release, the oldest version Tab supports and how it is signed in.
- Settings › Agents can install a missing provider and update an outdated one, showing the command's progress and output, and installs Antigravity CLI straight from Google after checking the download.

### Changed

- The model menu leaves out providers whose command line tool isn't installed.

## 0.115.0 - 2026-11-23

### Changed

- Every icon outside the Explorer is now drawn as an outline, including status dots, the loading spinner and the agent composer's Send, Stop and Dictate buttons.
- Source Control's Stage, Unstage and Discard buttons show icons instead of text symbols.
- Checked and unchecked tasks in agent replies look different again, as a checked box and an empty square.

## 0.114.1 - 2026-11-23

### Fixed

- Closing a worktree with a large build folder removes it instead of timing out and leaving it on disk.

## 0.114.0 - 2026-11-23

### Added

- The sidebar lists the agents and shells an agent runs in the background under its pane, with how long each has run.

### Changed

- The messages above an agent's message box share one glass style, with their icons and text lined up, and task
  progress and what the agent waits for now show as cards of their own.

## 0.113.3 - 2026-11-23

### Changed

- Coding agents working on Tab now quit the development app and its server when they finish.

## 0.113.2 - 2026-11-23

### Fixed

- New versions are released again after a change to the website's build stopped them at 0.107.0.

## 0.113.1 - 2026-11-23

### Fixed

- A quote you send to an agent shows the quoted words in the conversation instead of
  "Assistant quote".

## 0.113.0 - 2026-11-23

### Changed

- Tool calls in agent conversations say what they did in plain words, such as Run, Search web,
  Fetch, Find files and Load tools, instead of the tool's internal name.

## 0.112.0 - 2026-11-23

### Changed

- The sidebars' lists fade out at their top and bottom edges while there is more to scroll, instead of
  cutting off sharply.

## 0.111.0 - 2026-11-23

### Added

- Settings › Agents lists the Claude Code and Codex providers agent panes use, with each one's
  version and sign-in, and lets you add more, such as one signed in to another account.
- Each provider has its own executable, config folder, launch arguments, environment
  variables and Claude auto-compact limit, and you can turn it off.
- Star, reorder, hide or add models for each provider, and the model menu in agent panes
  follows that order and lists each provider by its name.

## 0.110.1 - 2026-11-23

### Changed

- The website's build tools live with the website instead of at the top of the repository.

## 0.110.0 - 2026-11-23

### Changed

- Images, files, videos and documents in agent conversations share one look: the same rounded
  cards and image frames, file icons and sizes in the composer, your messages, tool results and
  the agent's replies.
- Several images in a message or a tool result show as one mosaic, like the agent's own images,
  instead of small letterboxed boxes.
- Files you send appear as cards above your message, whether or not it has text.

### Fixed

- Images you attach to an agent message show right away, even on another computer's server,
  instead of failing with "Click to retry" while the agent starts.
- An image that can't load shows a short card with its name and what a click does, and loads
  again by itself when the server comes back.

## 0.109.0 - 2026-11-23

### Changed

- Sidebar cards in the Open Tabs layout name their project on the first line, above
  the tab's title.

## 0.108.1 - 2026-11-23

### Removed

- Agent panes no longer warn that the server is older than the app, since the update
  message at the bottom of the window already says so and offers Restart.

## 0.108.0 - 2026-11-23

### Added

- A terminal running a script, build or server shows a gray spinner and how long it has run
  in the sidebar and its pane header, while editors, pagers and remote shells stay idle.

## 0.107.0 - 2026-11-23

### Changed

- Messages above an agent's message box use the default text size, wrap to up to three
  lines instead of cutting off after one, and show an icon for errors, warnings, progress
  and information.

### Fixed

- An agent's “Waiting for approval” capsule no longer cuts off its own label.

## 0.106.0 - 2026-11-23

### Changed

- An agent's working timer shows only the time, without repeating the command already shown
  in the row above it.
- Tool calls in an agent conversation line up with the text of its replies.

## 0.105.1 - 2026-11-22

### Fixed

- An agent asked to close its worktree's tab now closes it, or tells you what closing would
  lose so you can confirm in the conversation, instead of leaving a question on another
  computer's screen.

## 0.105.0 - 2026-11-22

### Added

- An agent that hit its usage limit or has paused queued messages shows a pause icon in
  the sidebar and its pane header.
- An agent whose shells still run in the background, such as a dev server, shows a dim
  spinner once its turn ends.

### Changed

- An agent whose turn failed shows an error mark and sends an error notification,
  rather than looking like it waits for your answer.
- An agent pane shows as working as soon as you send a message.

### Fixed

- Agents keep showing as working in the sidebar while agents they started run in the
  background, and say they finished only once, after answering them.
- Stopping an agent no longer reports it as finished.

## 0.104.0 - 2026-11-19

### Changed

- The sidebar buttons and pane headers use outlined icons from @hugocxl/icons instead
  of system symbols, so every icon in Tab now comes from one set.

## 0.103.4 - 2026-11-18

### Changed

- Refer to Tab's icon library by its package name, @hugocxl/icons.

## 0.103.3 - 2026-11-18

### Changed

- The website always uses the newest @hugocxl design system, icons and figures,
  and updates when the design system has a new release.

## 0.103.2 - 2026-11-18

### Changed

- The README introduces Tab with a preview of the app and links to the new
  docs.

## 0.103.1 - 2026-11-18

### Changed

- The website has a new design, with docs that cover installing Tab, what each
  pane needs, remote Macs and the `tab` command, and the full changelog.

## 0.103.0 - 2026-11-18

### Added

- Agent panes have a Send Now button and Cmd-Option-Return to deliver a prompt
  into the running turn, while Return still queues it.
- Queued prompts can be edited with their attachments, and an edit that can't be
  saved stays available to retry, copy or stash.
- Drafts can be stashed and restored later with `/stashes` or the message box
  menu, keeping citations, review comments, settings and attachments.
- Oversized images can be attached as an optimized copy.
- Find searches a conversation's earlier history on the server and opens the
  message that matches.
- An agent's steps are saved, so a finished agent's steps still open after a
  restart.
- Closed conversations can be reopened, kept for a chosen time or deleted
  permanently from the conversation history.
- Codex permission requests and MCP forms appear as cards that offer exactly the
  provider's choices.
- A turn stopped by a usage limit shows when the limit resets, with Retry and
  Resume at Reset.
- Edit from Here rewinds a Claude conversation to an earlier message, keeping
  the full conversation in history and restoring files only when asked.
- Each turn shows whether its file changes are still being recorded, recorded,
  unavailable or outside Git, with Retry when recording failed.
- VoiceOver announces approvals, questions, failures and finished turns once.

### Changed

- Closing an agent pane keeps its conversation until you delete it or choose a
  retention period, instead of removing it after 30 days.
- Reverting files waits for other agents working in the same folder and puts
  every file back or none of them.
- Review windows show more context and saved comments from the checkpoint
  itself, not from the current files.

### Fixed

- Long pastes, clearing the draft and Edit as New Prompt now keep the draft's
  attachments accurate, including attachment-only messages.
- Loaded earlier messages stay in place when history is trimmed or the
  connection drops.
- Code blocks that use tildes or longer fences stay visible while a response
  streams.
- An agent's steps window updates when a step changes without adding new ones.
- Choosing an option in a question clears typed text, and typing clears the
  option.
- Requests from an agent that has ended are expired instead of answered.

## 0.102.0 - 2026-11-17

### Added

- Agent conversations include searchable command help, conversation forks, and
  complete Markdown exports through `/help`, `/fork`, and `/export`.

### Fixed

- `/clear` resets the conversation in its current pane while preserving an
  archive of its messages, attachments, tool output, and file checkpoints.
- Return runs selected commands, and compaction refreshes the context usage
  indicator when it completes.
- Commands validate arguments, aliases, attachments, and activity before sending,
  preserving the draft when a command cannot run.
- Typed and selected skills use the same execution path, with refreshed provider
  catalogs, plugin skills, descriptions, and argument hints.
- Copying a conversation includes its retained older messages, and prompt
  navigation explains when earlier history needs to load.

## 0.101.1 - 2026-11-17

### Fixed

- Moving between tabs stays quick while the Source Control sidebar is open.
- Streaming a simulator from a Mac whose screen is locked no longer gets stuck.

## 0.101.0 - 2026-11-16

### Changed

- Command palette host names are right-aligned and colored for better legibility.

## 0.100.0 - 2026-11-16

### Added

- Clicking a shell an agent left running in the background shows its command and
  its output as it runs.

## 0.99.2 - 2026-11-16

### Fixed

- Simple line icons, including the add and send arrows, use one consistent
  color instead of faded sections.

## 0.99.1 - 2026-11-16

### Fixed

- Switching tabs in the sidebar shows the new tab's panes at once instead of
  fading them in.

## 0.99.0 - 2026-11-16

### Added

- Tab keeps the Mac awake while a phone is paired, so the phone can reach it
  at any time; turn off Keep this Mac awake in Mobile settings to let it sleep.

## 0.98.1 - 2026-11-14

### Fixed

- Agent panes no longer list every connector that needs signing in, and MCP
  servers that fail to start are reported together in one line.

## 0.98.0 - 2026-11-14

### Added

- Agent panes show each running agent's type, current step and elapsed time,
  and keep finished and failed agents listed until your next prompt.
- Clicking a running or finished agent opens the steps it took.
- Escape stops a working agent, and Allow and Deny can be given shortcuts.
- A failed or stopped turn offers Retry, and a message you sent can be edited
  as a new prompt.
- A turn's file changes can be reverted, all at once or one file at a time,
  with a warning when a file has changed since.
- A Claude conversation can be forked from an earlier message.
- Approvals offer Always Allow for a tool for the rest of a Claude
  conversation, and Deny with Reason.
- Settings → Privacy has Load Remote Images; by default an image the agent
  names loads only when you click it.
- Messages a long conversation no longer shows can be loaded back with Show
  earlier messages.
- Tool rows show when they are running, interrupted or failed, how long they
  took, and their whole output on request.
- Edits show their diff in the conversation, with added and removed line
  counts.
- Tool rows have a menu to open the file, copy its path, command or output,
  and run the command in a terminal.
- Find also searches tool names, commands and output.
- Up Arrow in an empty composer recalls earlier prompts.
- Copy Conversation as Markdown is in the conversation's menu and the `/copy`
  command.
- The plan mode switch is always visible in the composer, and `/plan` toggles
  it.
- Increase Font Size and Decrease Font Size scale an agent pane's text.
- Files can be dropped anywhere on an agent pane; files from the project become
  `@` mentions, and a very long paste becomes an attachment.
- Agent panes say when the agent is retrying or rate limited, and when their
  server is older than the app.
- Hovering an answer's footer shows the turn's tokens, cost and model, and the
  context window's details offer Compact conversation.
- Control-Command-Up and Control-Command-Down move between prompts,
  Control-Command-O opens the prompt outline, Command-Return submits a question
  form, and Page Up and Page Down scroll the conversation from the composer.
- Dictation shows your words as you speak and counts down its time limit.
- A notice says how many background agents a restart or model change stopped,
  and changing the model asks first when it would stop them.

### Changed

- The line under a working agent names its current step and counts whole
  seconds.
- Answers use the full width of a narrow pane.
- Agent conversations update with only what changed, so long conversations
  stream more smoothly.
- The `/` menu lists the agent's commands and skills first, with descriptions.
- The model and reasoning effort can be changed while the agent works and apply
  to the next prompt.
- Code blocks over 40 lines fold behind Show all lines, and every code block
  names its language.
- A selection can be dragged across paragraphs, code blocks and tables of one
  message.
- A turn shows one task list with its latest state instead of a card for each
  update.
- The summary of completed work counts failed tools and no longer counts
  thinking as tool calls.
- A turn's changed files are listed open when there are twelve or fewer.
- Stop is quieter than Send, and an empty conversation names its project and
  branch.
- Closed agent conversations untouched for 30 days are deleted with their saved
  changes, outputs and attachments.

### Fixed

- Claude's slash commands now appear in the `/` menu.
- Long conversations keep more of their history and say how many earlier
  messages they no longer show.
- File names such as `main.rs` in an answer are no longer turned into web
  links, and text such as `origin/main` is no longer styled as a file.
- Messages above the composer no longer vanish while the agent responds or
  linger beside an unrelated Refresh button.
- Labels of running agents and queued prompts are no longer cut off when there
  is room.
- Wrapped code keeps its indentation.
- Finishing a turn no longer folds rows you had open or moves the conversation.
- Half-written Markdown no longer flickers as a heading or raw table while it
  streams.
- Large diffs keep their beginning and say when they were cut.
- A turn Claude starts when a background agent finishes shows as working and
  can be stopped.
- Codex subagents no longer end their parent's turn early, and a stop that
  cannot reach the agent ends the turn instead of leaving it working.
- Scrolling continues through code blocks and tool output, and wide code and
  tables scroll sideways when the sidebar swipe gesture is on.
- A command that fails with "permission denied" is no longer shown as denied by
  you.
- Composer controls show keyboard focus, and code blocks, tables and tool
  output are labelled for VoiceOver.

## 0.97.1 - 2026-11-13

### Fixed

- Sending a message in an agent pane no longer flashes a card over the
  composer.
- Stopping an agent no longer reports that it failed, and tools it was running
  show as interrupted.
- A message sent after stopping an agent, or after a failed response, is sent
  right away instead of waiting in a paused queue.
- Stopping an agent just as it finishes, during a follow-up or during a Codex
  compaction no longer adds false notices, loses the follow-up or ends the
  conversation.
- Prompts that need review no longer keep an agent pane looking busy.

## 0.97.0 - 2026-11-13

### Changed

- Sidebar card titles are slightly bolder, and each card's project name uses the
  primary text color.

## 0.96.0 - 2026-11-12

### Added

- Agent panes offer a searchable prompt outline, previous and next prompt
  navigation, and searchable conversation history.
- Current task progress stays within reach above the agent composer and opens
  the corresponding task list.
- Comments on recorded turn changes retain their file and line context, survive
  reopening, and collect into an editable follow-up draft.

### Fixed

- Stop remains available while drafting a follow-up, and closing an agent pane
  asks before stopping its running background agents.
- Queued prompts support multiline editing without blocking other windows,
  preserve keyboard focus during updates, and remain reachable in short panes.
- Agent questions focus missing answers, background-agent rows support keyboard
  activation, and historical diff controls follow the conversation's appearance.

## 0.95.1 - 2026-11-12

### Fixed

- An agent pane's working timer stays at the bottom of the conversation, even
  after you send a message while the agent works.
- An agent pane's working timer pauses while the agent waits for your answer and
  resumes when you reply, and finished turns leave that wait out of their time.

## 0.95.0 - 2026-11-12

### Changed

- Sidebar status indicators align at the right edge, pane icons stay on the left,
  and tabs with multiple panes omit the title icon.

## 0.94.1 - 2026-11-11

### Changed

- Terminals run on the stable 1.0 release of Ghostty's terminal engine.

## 0.94.0 - 2026-11-11

### Changed

- Update notices show failures, retries and connection status clearly, and offer
  ready app updates before restarting an older server.
- Restart confirmations account for open agent sessions as well as terminals.

### Fixed

- Restarting after an update no longer freezes while saving agent drafts, and
  cancelling a quit leaves the installed update ready to restart.
- Interrupted updates preserve the installed app, running bundles and other
  profiles' downloads, while invalid downloads can be downloaded again.
- Update commands time out when stalled, and server restarts finish only when
  a new server instance connects.

## 0.93.0 - 2026-11-11

### Added

- Agent panes list the agents Claude is running above the composer, with their
  progress, and clicking one shows the step that started it.

## 0.92.0 - 2026-11-10

### Changed

- App icons now come from the shared IconsCXL library used by Tab for iPhone and iPad.

## 0.91.1 - 2026-11-10

### Fixed

- The palette's new pane commands list projects on every computer, not only
  the one the sidebar shows.

## 0.91.0 - 2026-11-10

### Added

- A new website introduces Tab's terminal, agent, simulator and browser panes,
  with download and installation guidance.

### Changed

- Tab's light and dark themes use warm neutrals and ochre accents that match
  the website, with clearer text, selections and terminal colors.
- The project overview now shares the website's messaging and product screenshot.

### Fixed

- Editor, diff, Files and Source Control views update their colors when the
  theme changes, including after being hidden.

## 0.90.0 - 2026-11-10

### Changed

- The agent composer fits on one row, with a larger attach button and one selector for the model and its reasoning effort.
- Send, Stop and Dictate share one button that shows whichever applies to your draft and the agent's state.
- The conversation scrolls behind the composer and the queued prompts, questions and notices above it, which float on glass.
- Queued prompts read like the conversation, with their actions shown on hover.
- A pending question appears only in its form above the composer, not also in the conversation.
- Several images in one message show as a compact grid.

### Removed

- Reading agent responses aloud.

## 0.89.2 - 2026-11-09

### Fixed

- Turning the sidebar on in Settings shows it even while a pane is expanded.
- The command palette's pane position commands are unavailable for servers too old to apply them.
- VoiceOver reads folders in the Git panel's tree view as buttons and says whether they're expanded.
- The sidebar does less work each time it redraws its cards.

## 0.89.1 - 2026-11-09

### Fixed

- Closing the last pane in a worktree asks before removing the worktree and its
  files, keeping the pane open when you cancel.

## 0.89.0 - 2026-11-09

### Changed

- Expanding a pane hides both sidebars and restores their previous visibility when
  you restore the pane.

## 0.88.0 - 2026-11-09

### Added

- Queue follow-up prompts with controls to edit, reorder, remove or send them immediately,
  and recover pending work after reconnecting or restarting.
- Answer agent question forms with choices, custom text and private answers directly in the conversation.
- Toggle plan mode with Shift-Tab or its removable chip.
- Dictate messages on your Mac and read completed agent responses aloud.

### Changed

- Agent composers use a continuous rounded border, center in empty conversations and adapt their controls to narrow panes.
- New agent conversations default to full access without an access selector in the composer.
- Completed approvals and question answers remain visible in the conversation, with private answers hidden.

### Fixed

- Drafts retain text, attachments and citations across app restarts, and sending clears only the draft that was accepted.
- Retrying an interrupted submission does not duplicate accepted work, and stopping pauses pending prompts.
- Screenshot attachments show the complete image instead of cropping it into narrow tiles.

## 0.87.0 - 2026-11-09

### Added

- The Git sidebar footer switches changed files between a list and a collapsible
  folder tree aligned with Explorer, and remembers your choice.

## 0.86.0 - 2026-11-09

### Added

- Position panes at the left, right, top or bottom of a tab in thirds, halves or two thirds
  from the command palette, while keeping the other panes together.

## 0.85.0 - 2026-11-09

### Changed

- Selected sidebar cards use a translucent glass surface again in both interface styles.

## 0.84.0 - 2026-11-09

### Changed

- Tab draws every icon from its own two-tone icon set, including file types, agent logos and Git hosts, so
  icons share one size and style across the app.
- Terminal rows in the sidebar show an icon for the running command, such as node, npm, pnpm or python.
- Browser and simulator panes have colored marks in the sidebar that match terminal and agent panes.
- Sidebar cards show a plain branch icon beside their Git location.

## 0.83.1 - 2026-11-09

### Fixed

- A Claude Code card keeps showing that it's working after a turn ends while its shells or agents still run in the
  background.

## 0.83.0 - 2026-11-09

### Added

- `tab tab close` closes a tab and its panes from the command line or an agent, as Close Tab does.

### Changed

- Agents and scripts can close the pane or tab they run in with `tab pane close self` or `tab tab close self`.

## 0.82.0 - 2026-11-09

### Changed

- The Files panel in a Home tab shows the focused terminal's folder and follows it as you change folders, instead of
  staying empty.

## 0.81.1 - 2026-11-09

### Fixed

- Releases no longer fail now and then while checking conversation mentions in the agent composer.

## 0.81.0 - 2026-11-09

### Changed

- Sidebar pane rows show each pane's icon while it is idle and its status while it works, in place of an empty circle.
- A card's title shows its pane's icon in color, or an empty circle while several panes are idle, and the most
  pressing status among its panes.
- A shell's full folder follows its name in a card's title and pane rows, and Home cards no longer add a folder line.
- The close button on a hovered card always shows its circle.

## 0.80.0 - 2026-11-09

### Changed

- Sidebar icons, branches and favicons appear as soon as the app opens, from what it showed last time, and update once
  the server answers.
- A card's Git icon and branch no longer wait for GitHub to look up the pull request.
- Project icons are found faster in large repositories.

### Fixed

- A project's icon now appears on its cards in the Open Tabs layout when it loads after the card is drawn.

## 0.79.0 - 2026-11-08

### Changed

- Sidebar cards list every pane in a tab with what it is doing, and show the folder or Git branch and the project
  below them.
- A card's title says what the tab is about whichever pane is focused, from its agent's task, a running command
  or its shell, and wraps to two lines.
- Native agent chats take the short title Claude Code or Codex gives the conversation.
- Pane statuses use system symbols, with a spinner while an agent works, and terminals, folders and Git use
  Pierre's colored icons.
- Browser panes show the page's favicon in the sidebar.
- Sidebar cards sit flush with hairlines between them, and look the same in the glass and classic interfaces.

## 0.78.1 - 2026-11-08

### Fixed

- Validating a change before a commit no longer flashes test windows on screen.

## 0.78.0 - 2026-11-08

### Changed

- The Tab and Tab Light themes pair Cursor's quiet neutral grays with Claude's warm terracotta accent and softer
  colors.

## 0.77.0 - 2026-11-08

### Added

- Agents can list the panes on screen and focus, close, zoom, move, swap, resize and even them out, so requests such
  as "close the one on the right" or "make this bigger" just work.
- Agents can open a pane below, above or to the left of theirs, or beside another pane, when you ask for one there.

### Changed

- Agent panes always know they run in Tab and how to drive it, even without the integration in Settings, so loose
  requests such as "open a terminal here" or "show me the page" no longer need exact instructions.
- Agents read "a new tab" said in passing as a pane beside theirs, and add a sidebar card only when you ask for one.

## 0.76.0 - 2026-11-08

### Changed

- The Projects sidebar layout shows the same open tabs as Open Tabs, grouped under their projects, and hides
  checkouts, worktrees and projects with no tab open.
- Tabs from another computer that isn't connected yet show dimmed in the sidebar until it connects.

## 0.75.1 - 2026-11-07

### Fixed

- The simulator picker's rows fill the list again instead of crowding to the right.

## 0.75.0 - 2026-11-07

### Removed

- The agent response font setting is gone; agent replies use the interface font.

## 0.74.1 - 2026-11-07

### Fixed

- Releases with Finder folder icons build and ship again.

## 0.74.0 - 2026-11-07

### Added

- Settings → Interface → Agent response font sets agent replies in New York,
  Charter, Iowan Old Style, Georgia, Athelas or Palatino.

## 0.73.0 - 2026-11-07

### Changed

- Folders show the Finder's folder icon, and the Files tree's chevrons are
  sharper and quieter.

## 0.72.0 - 2026-11-07

### Changed

- The right sidebar looks like the left one: its tabs and close button sit in
  a row at the top, each tab's buttons sit in a row at the bottom, and it has
  no card or button rail of its own.

## 0.71.1 - 2026-11-07

### Fixed

- A simulator pane on another computer shows its simulator again after the
  connection comes back, instead of asking to reconnect.

## 0.71.0 - 2026-11-07

### Changed

- The app icon has a new warm off-white background.

## 0.70.0 - 2026-11-07

### Added

- Settings → Notifications chooses where in-app notifications appear, and how
  Working, Blocked, Error and Done are shown in tabs, system notifications, the
  Dock badge and sounds.
- Statuses can play soft synthesized bubble sounds, each picked and previewed
  in its status page.
- The Dock icon counts the panes that need you.
- Several notifications at once stack in a pile that fans out into a list when
  you point at it, and stay until you move away.

### Changed

- Every in-app notification, including copies, errors and an offline server,
  now looks like the update notification and appears in the same corner.

## 0.69.0 - 2026-11-06

### Changed

- Sidebar cards are divided by a thin line, hidden beside the selected card.

## 0.68.1 - 2026-11-06

### Fixed

- Opening Files or Source Control with its shortcut now gives the panel the
  keyboard, so you can move through it with the arrow keys right away.

## 0.68.0 - 2026-11-06

### Changed

- Device panes and tabs are now called simulator panes and tabs everywhere,
  including `tab simulator` and `tab pane new simulator` in the command line.
- New Simulator Pane is ⌥⌘S and New Simulator Pane Below is ⌥⌘⇧S.

### Fixed

- The shortcut for a new simulator pane works, instead of hiding the Dock.

## 0.67.0 - 2026-11-06

### Changed

- Sidebar tab cards show their project's icon and name at the bottom instead of
  the top.

## 0.66.0 - 2026-11-05

### Added

- `tab agent read`, `tab agent wait` and `tab agent send` read an agent pane's
  latest reply, wait for it to finish, and message it.
- `tab pane new agent --fork --project` starts a branch of the conversation in
  another project, such as a worktree, so branches that change files don't
  change the same ones.
- `tab pane new device`, `tab pane new editor`, `tab pane new diff` and
  `tab tab new device` open simulators, files and their changes in the app.
- `tab session press` presses arrows, Space, Delete, Home, End, Page Up and Down,
  F1 to F12, letters and digits, with Ctrl, Alt and Shift.

### Changed

- Keys from `tab session press` reach programs the way the app's keyboard sends
  them, following the program's keyboard modes.
- The skill that teaches agents to use `tab` covers branching into worktrees,
  following branches, agent panes, tabs of other computers, and the new panes.

### Fixed

- `tab server start` starts the server again when run from inside Tab's app
  bundle.
- The skill's `tab new browser` example names the real `tab tab new browser`
  command, and its `--directory` example uses a path that works from anywhere.

## 0.65.0 - 2026-11-05

### Changed

- Settings lists, such as privacy permissions, agents, browser profiles and
  paired phones, show one row per entry, lined up like every other setting.
- The Interface, Themes and Shortcuts pages in Settings use the same layout as
  the other pages.
- Browser profiles are renamed, cleared and deleted from a menu on their row,
  and renaming asks for the new name.

## 0.64.0 - 2026-11-05

### Added

- Ask an agent to branch the conversation and it opens one agent pane per
  branch beside it, each knowing the conversation so far and starting on its
  own part of the work.
- `tab pane new agent` and `tab tab new agent` take a first message for the new
  agent after `--`, with or without `--fork`.

### Fixed

- Agents in Tab's agent panes know they run in Tab, so asking for panes opens
  real panes instead of hidden subagents.
- A forked Claude conversation leaves out what the original says after the
  fork.

## 0.63.2 - 2026-11-05

### Fixed

- Attaching to a terminal that ends at that moment shows its last output
  instead of failing.

## 0.63.1 - 2026-11-05

### Fixed

- The release checks no longer fail when agent composer suggestions load slowly.

## 0.63.0 - 2026-11-05

### Changed

- Each computer's server keeps its tabs and split layouts, so every Mac
  connected to it shows the same tabs and sees changes made on the others.
- Each Mac keeps its own selected tab, focused pane, zoom and pane titles for
  the tabs it shares with other Macs.
- Closing a pane on any Mac ends its terminal, and a terminal that ends closes
  its pane on every Mac.
- When two Macs show the same terminal, the Mac in use sets its size.
- A remote server's tabs stay visible while it is offline, and can change again
  once it reconnects.
- Existing Terminals is now Detached Terminals and lists running terminals no
  tab shows.
- Restoring a backup adds its saved panes beside a project's open ones instead
  of replacing them.

## 0.62.0 - 2026-11-05

### Changed

- The right sidebar's Explorer and Git panels share the panes' background, and
  turn to glass only when glass panes are on.

## 0.61.0 - 2026-11-05

### Changed

- New Terminal in Project and New Agent in Project show the New worktree and
  base branch buttons at the bottom left, leaving the search field room for
  the worktree's name.
- New worktree rows name the other computer a project is on, and palette rows
  show computer names in a heavier weight.

## 0.60.1 - 2026-11-05

### Fixed

- Releases no longer fail now and then on tests of copy buttons and media
  previews that depended on timing.

## 0.60.0 - 2026-11-05

### Changed

- A new device pane's device list takes the keyboard: the arrow keys move the
  selection and Return opens the device.
- The device list sits on an inset card with the same rows, hover and selection
  as the app's other lists, and running devices show an accent dot.

## 0.59.0 - 2026-11-05

### Changed

- The Glass interface style's window is ordinary desktop vibrancy, like other
  Mac apps, rather than a glass sheet of its own.
- Glass panes project the desktop's colors through their glass and catch its
  light at their edges, as Rex's panes do: the window's darkening is cut out
  under each pane, so its glass sees the desktop rather than the chrome.

## 0.58.0 - 2026-11-05

### Added

- New Agent in Project (Cmd-Shift-O) works like New Terminal in Project but
  opens an agent, in a project, a new worktree or a pull request's worktree.

### Fixed

- The Open Tabs sidebar layout leaves out computers with no tab open, so tabs
  from a single computer show without a heading.

## 0.57.0 - 2026-11-05

### Changed

- The Files and Source Control headers in the right sidebar match a pane's
  header, with the same spacing, title and buttons.

## 0.56.0 - 2026-11-04

### Added

- Type /resume in an agent pane to continue a Claude Code or Codex
  conversation you started outside Tab in the same folder, with its
  transcript so far.

## 0.55.1 - 2026-11-04

### Changed

- The Open Tabs sidebar layout shows a heading per computer only when its tabs
  come from more than one computer.

## 0.55.0 - 2026-11-04

### Added

- New Terminal in Project (Cmd-Shift-N) can make a new worktree: press Tab to
  switch between Current checkout and New worktree, type its name, and press
  Return to get a terminal in it.
- A second chip, or Shift-Tab, chooses the branch a new worktree starts from,
  and it starts from the remote's latest copy unless you choose the local
  branch in the row's actions.
- Type a pull request number such as #482 in New worktree mode to check it out
  into its own worktree.
- Hovering a sidebar card shows a check button that closes its tab; closing a
  worktree's tab removes the worktree and keeps its branch, asking first
  unless Tab made it and nothing in it would be lost.
- Worktree cards show the branch they started from and how many commits they
  are ahead, with details in their tooltip.
- Settings → Interface → Sidebar layout can list only your open tabs, oldest
  first, each card naming its project.

### Changed

- Setup commands for a quick worktree run in its first terminal, so you can
  watch them, and Tab remembers your approval until they change.
- Asking for a worktree whose branch another worktree has open takes you to
  that worktree instead of failing.
- New Terminal in Project lists the current project first and Home last, and
  remembers whether you last chose a worktree.

### Fixed

- A new terminal opened in another project starts in that project's folder
  instead of the folder of the terminal you were in.
- A worktree that fails to be created no longer leaves its new branch behind.

## 0.54.0 - 2026-11-04

### Added

- `tab device` lists, starts and shuts down a server's simulators and emulators,
  and takes screenshots, taps, types, presses buttons and opens URLs on them, so
  an agent in a remote terminal can check its own UI work.
- `tab forward PORT` and a remote tab's Forwarded Ports menu make a port of the
  server reachable on this Mac's localhost, such as for a phone on your desk.

### Changed

- Browser panes in a remote tab load pages through that server, so `localhost`
  is the server's dev server, with their own cookies per server and a "via" label
  in the address bar.
- Device panes in a remote tab show that server's simulators and emulators,
  streamed as video, so apps built and served there run where you see them.

## 0.53.0 - 2026-11-04

### Changed

- The update chip at the bottom right uses diffused glass, so its message stays
  readable over busy panes.

## 0.52.0 - 2026-11-04

### Changed

- In the Glass interface style, the window and glass panes let more of the
  desktop's color through, and pane edges catch its light instead of drawing a
  border.

## 0.51.0 - 2026-11-04

### Added

- `tab pane new terminal|agent|browser` adds a pane beside the terminal or agent
  you run it from, and `tab tab new terminal|agent|browser` adds a tab to Home.
- `tab worktree new PROJECT --pr NUMBER` checks out a pull request in a new
  worktree.

### Changed

- The `tab` command line is reorganized so that each command reads
  `tab <noun> <verb>`, and server commands never open anything in the app:
  `session create` is now `session new`, `end` is `stop`, `discard` is
  `remove`, `send-keys` is `press` and `read-screen` is `read`.
- `project add` and `delete` are now `project new` and `remove`, and
  `worktree create` is `worktree new`.
- `session new` takes its project with `--project`, and outside Tab it starts
  in Home.
- `session create --open`, `session open`, `agent new`, `agent fork` and
  `browser open` are replaced by `tab pane new` and `tab tab new`.
- Timeouts are given in seconds everywhere with `--timeout`, and browser
  commands name a browser by the ID that `pane new browser` prints.
- `install-skills` is now `integrations install --dir`, and the agent hooks run
  `tab integrations context` and `tab integrations report`, which Tab updates
  when it starts.
- `tab --help` groups commands by where they run, every command has its own
  `--help`, and errors name the command and how to get its help.
- Browser `reload`, `back`, `forward` and the storage and cookie changes print
  `ok`, and `browser list` prints `id` instead of `tabId`.
- `tab server stop --force` needs `--yes`, since it ends every terminal.

### Fixed

- `session events` prints tab-separated lines unless `--json` is given, as its
  help now says.

## 0.50.0 - 2026-11-04

### Added

- Cmd-Opt-A opens a new agent pane beside the focused pane, and adding Shift to
  Cmd-Opt-A, Cmd-Opt-B or Cmd-Opt-D opens the agent, browser or device pane
  below it instead.

### Changed

- New Device Pane moves from Cmd-Opt-P to Cmd-Opt-D.

## 0.49.0 - 2026-11-04

### Changed

- The right sidebar's Files and Source Control buttons now stand in a column
  beside it, with the button that hides the sidebar at the bottom.

## 0.48.0 - 2026-11-04

### Added

- `tab agent fork` opens a copy of an agent conversation in a new agent pane,
  with its transcript, model, effort and access, so you can carry on two ways
  at once.
- `tab agent new` opens a new agent pane, and `tab session create --open` and
  `tab session open` show a terminal in a pane, beside the agent or terminal
  that asked.

### Fixed

- Agents in agent panes can now use the `tab` command and know which agent and
  project they are, so asking one for a new terminal or agent pane opens it
  beside the conversation instead of starting it out of sight.

## 0.47.0 - 2026-11-03

### Added

- Claude Code and Codex now tell Tab through their own hooks when they start
  working, need you or finish, so badges and notifications no longer rely on
  reading the screen; reopening Tab adds the new hooks to agents already set up.
- Programs in Tab terminals can show macOS notifications with OSC 9 or OSC 777,
  such as when a build or test run finishes.
- Every terminal has a readable name, such as `wispy-cedar`, that `tab session`
  commands accept in place of its ID.
- `tab session events` follows terminals starting and ending, agent states and
  notifications as they happen.
- Settings has a Privacy page that shows which permissions programs in Tab
  terminals have, with shortcuts to change them.
- Tab tells you when its server stopped unexpectedly, so terminals that closed
  with it aren't a mystery.

## 0.46.0 - 2026-11-03

### Added

- Settings has an Integrations page that teaches Claude Code, Codex, OpenCode
  and Pi to use Tab, with a skill and a hook that tells an agent which Tab
  terminal it runs in.
- `tab integrations` shows, installs or removes the same agent integrations
  from a shell.
- Settings → Integrations opens an agent tab, ready to send, that brings your
  shortcuts, font, cursor and colors over from Ghostty, iTerm2, kitty, WezTerm,
  Alacritty, Warp, tmux or Terminal.

### Fixed

- Programs in Tab terminals can now ask for the camera, microphone, contacts,
  calendars, photos, location, Bluetooth or control of other apps, instead of
  being denied without a prompt.

## 0.45.0 - 2026-11-03

### Added

- An empty Home now welcomes you with actions for terminal, agent, browser and
  device tabs, plus a short guide to tabs and panes.

## 0.44.0 - 2026-11-03

### Fixed

- Typing on your Mac's keyboard now reaches iOS simulators in device panes
  instead of requiring clicks on the on-screen keyboard.

### Added

- Device panes for iOS simulators have a Simulate Hardware Keyboard switch in
  the header and More menu to bring back the on-screen keyboard.

## 0.43.0 - 2026-11-02

### Changed

- The project page now shows Tab's workspace, key capabilities and installation
  steps.

## 0.42.2 - 2026-11-02

### Changed

- Agent conversations now use a narrower reading width.

## 0.42.1 - 2026-11-02

### Fixed

- Glass mode uses a flat, translucent workspace background that preserves your
  palette colours without a full-window Liquid Glass layer.

## 0.42.0 - 2026-11-02

### Changed

- Remote server management now lives in Settings instead of a workspace pane.

### Removed

- The Remote Servers pane is removed from saved layouts while preserving other
  panes and their sessions.

## 0.41.0 - 2026-11-02

### Added

- Interface settings offer automatic, light or dark appearance, native glass,
  glass pane backgrounds, sidebar gestures and width preservation.
- Snappy, Natural and Off animation styles control pane and sidebar transitions.

### Changed

- Glass brings theme-tinted translucent backgrounds to the workspace, panes,
  side panels and Settings while respecting Reduce Transparency.
- The command palette and its Actions menu always use denser native glass for
  clearer text, independently of the interface style.

## 0.40.0 - 2026-11-02

### Removed

- Voice recording and terminal dictation, including their commands, shortcuts
  and microphone permissions.

## 0.39.0 - 2026-11-02

### Added

- Terminal settings show live previews of the font, cursor and selection, and an
  Advanced Font Settings page sets character spacing, line height, ligatures, font
  smoothing and fallback fonts.
- Terminals can raise text contrast, keep program colors to the theme palette, and
  use the Display P3 color space.
- Cursor blink speed, smooth trackpad scrolling, a flash when copying, rounded
  selection corners and theme-based selection colors are now settings.
- The Option key can send Alt automatically on U.S. keyboard layouts, or on only
  the left or right Option key.
- Links that open other apps ask first by default, and terminals can show generated
  titles with the running program and its folder.
- The startup command sets the program, with arguments, that new terminals run.

### Changed

- New tabs and splits always start in the source terminal's folder.

### Removed

- Custom key bindings, font overrides, transparency, padding, scroll speed, mouse
  reporting and other terminal settings that the new Terminal page doesn't show.

## 0.38.0 - 2026-11-02

### Changed

- Server settings show the running version and offer a restart to finish updating,
  with status messages consistent with automatic updates.
- Terminal session settings now live under Terminal, with shell integration
  enabled by default and its troubleshooting override kept out of Settings.

## 0.37.0 - 2026-11-02

### Changed

- Settings now has a Themes page with visual theme cards, color previews, and
  separate selections for light and dark mode.

## 0.36.0 - 2026-11-02

### Changed

- Keyboard settings are now called Shortcuts, with a filter for commands and
  assigned keys and separate groups for each shortcut category.

## 0.33.0 - 2026-11-02

### Added

- Files show consistent type-specific icons across the explorer, agent file
  picker, search results, Git views, pane headers, sidebar cards, links and
  previews, with matching folder icons and light and dark appearances.

## 0.32.0 - 2026-11-02

### Added

- Device panes show a live iOS simulator or Android emulator next to your
  terminals, agents and browsers, where you can tap, scroll, type and paste,
  press Home, rotate, switch dark appearance, take screenshots, and start or
  shut down the device.
- Right-clicking a sidebar card offers New Pane, which adds a terminal, agent,
  browser or device pane to that card.

### Changed

- The sidebar's + button is now New Tab, offering Terminal Tab, Agent Tab,
  Browser Tab and Device Tab, each of which always adds a new card.
- A project with nothing open offers a terminal, agent, browser or device pane.
- New Browser Pane and New Device Pane now add the pane to the current tab.

## 0.31.2 - 2026-11-02

### Fixed

- Updated checks for remote project location tooltips in the sidebar.

## 0.31.1 - 2026-11-02

### Fixed

- Agent messages, changed-file cards and expanded tool results now stay within
  the same maximum message width.

## 0.31.0 - 2026-11-02

### Changed

- Sidebar host headings are smaller and dimmer, and project headings use larger
  icons with compact action buttons that appear on hover.
- Clicking a project heading now expands or collapses its cards.
- Project headings no longer show a globe icon for remote projects.

### Fixed

- Newly added Git projects now show the button for creating a worktree without
  requiring an app restart.

## 0.30.0 - 2026-11-02

### Changed

- Agent conversations and the chat input now use lighter text, and your messages
  have a translucent primary-color background with tighter, consistent line spacing.
- The agent chat input now suggests making changes, mentioning files and running
  commands.

### Fixed

- The answer's copy button now stays hidden while the agent is still working,
  including between tool calls.

## 0.29.0 - 2026-11-02

### Added

- Closing an agent tab now asks for confirmation while the agent is working or
  waiting for input, using the existing running-process confirmation setting.

## 0.28.0 - 2026-11-02

### Changed

- Agent tool calls now show the tool's name and what it ran in a code chip, and an
  opened tool call shows its result in a bordered box.
- A finished agent turn starts with a summary of its tool calls and messages, which
  opens to show the work.
- An agent's answer now shows how long its turn took and when it finished.
- A running agent turn now shows a live timer to a tenth of a second at its bottom,
  instead of a header under your message.
- Agent conversations and the message box are wider, and messages fill at most 80% of
  the width.
- Your messages in an agent chat now have the same rounded corners as sidebar cards.

## 0.27.0 - 2026-11-02

### Changed

- Agent chat suggestions for `/` and `@` are now a compact, translucent list with
  one line per option, centered and tucked behind the message box.
- Agent conversations now run right up to the message box, without a gap.

## 0.26.0 - 2026-11-02

### Changed

- Updates now speak through one floating chip at the bottom right of the window,
  instead of a sheet, alerts and a sidebar card.
- A new version waits for you: Update downloads it in the background with its
  progress, and Restart installs it.
- Restarting for an update that would end running terminals asks first, right in
  the chip.
- Check for Updates shows that it is checking, then whether you're up to date or
  why the check failed, with Try Again.

### Added

- After an update, a chip says which version you're on and opens What's New.
- When this Mac's server still runs an older version, a chip offers to restart it.

## 0.25.1 - 2026-11-01

### Fixed

- Sidebar buttons keep the same gap above and below them as the space between
  panes.

## 0.25.0 - 2026-11-01

### Changed

- The command palette uses the standard font size, smaller icons and slightly
  shorter rows, with bolder row titles.

## 0.24.4 - 2026-11-01

### Changed

- Contributor guidelines no longer ask agents to watch every release build.

## 0.24.3 - 2026-11-01

### Fixed

- A new terminal on a remote server's Home opens under that server in the
  sidebar instead of switching the sidebar to Remote Servers.

## 0.24.2 - 2026-11-01

### Changed

- The readme, license and documentation describe Tab on its own.

## 0.24.1 - 2026-11-01

### Fixed

- Remote servers reconnect when the app starts, so their sidebar cards show
  live agents, branches and activity without being clicked first.

## 0.24.0 - 2026-11-01

### Changed

- Agent conversations draw their controls and tool icons with system symbols,
  matching the rest of the app.

## 0.23.0 - 2026-11-01

### Added

- Sidebar and pane header buttons show a glass tooltip with the action's
  shortcut.
- The sidebar filter opens from its icon into a Filter field, and its menu
  picks All hosts, This Mac or a remote server.
- Typing a host's name in the sidebar filter keeps everything on that host,
  and the matching text is highlighted in the headings.

### Changed

- Sidebar buttons are full circles, and pane header buttons smaller circles;
  the collapsed sidebar toggles match the pane header buttons.
- The + button in the sidebar is a circled plus and its menu also opens a new
  browser, replacing the globe button.
- Add Project moves to a button in the sidebar footer, replacing the row at the
  end of the list.
- Remote server management opens from its own globe button in the sidebar
  footer.
- Buttons side by side in the sidebars keep the same space between their icons.

## 0.22.1 - 2026-11-01

### Changed

- `/clear` in an agent chat starts a new conversation instead of resetting
  Claude's context under the old transcript.
- The `/` menu no longer lists Claude commands that don't work in a chat, or
  skills twice; `/permissions` replaces the duplicate `/access`.

### Fixed

- Messages that start with a file path are sent normally instead of being
  rejected as unknown commands, including follow-ups while the agent works.

## 0.22.0 - 2026-11-01

### Added

- Sidebar cards show how long an agent has been working next to its activity
  indicator.

### Removed

- Sidebar cards no longer show a gray dot when nothing is happening.

## 0.21.2 - 2026-11-01

### Changed

- The bundled third-party notices now credit Ghostty and herdr and list only the
  T3 Code artwork Tab still uses.

## 0.21.1 - 2026-11-01

### Changed

- Release guidelines for contributors now pull the latest changes even with
  uncommitted work in progress.

## 0.21.0 - 2026-11-01

### Changed

- Pane headers show a spinner while an agent works and a dot while it waits
  for you, for agent tabs and agents in a terminal alike.
- Agent tabs show Claude Code's or Codex's logo in their header, as a terminal
  running the same agent does.

### Fixed

- Clicking inside an agent, editor or browser pane makes it the focused pane
  and clears its finished-agent dot.
- Agent tabs take their conversation's title in the tab, window title, sidebar
  filter and Command Palette instead of staying "Agent".

## 0.20.0 - 2026-11-01

### Added

- A Command Palette button next to New Terminal at the top of the sidebar.

## 0.19.1 - 2026-11-01

### Fixed

- A Claude Code follow-up sent while a tool runs no longer leaves the chat
  stuck on working.
- A follow-up sent just as the response finishes starts a new response instead
  of failing.

## 0.19.0 - 2026-11-01

### Changed

- Agent chat composer controls no longer show focus rings.

## 0.18.0 - 2026-11-01

### Added

- Send follow-up messages while an agent works, with active-response steering
  for Codex, queued input for Claude Code, and separate Send and Stop buttons.
- Browse provider-specific chat commands, including Claude session commands
  and personal command files, plus native Codex compaction and code review.

### Changed

- The model picker now groups models into provider submenus.
- Agent chat model, reasoning and access choices persist across restarts and
  become defaults for new conversations.
- Native agent sidebar cards show provider icons, conversation titles and the
  same working, attention and unread completion states as terminal agents.
- The chat input uses a lighter elevated background in light mode.
- Use /new, /skills, /status and /permissions in chat; /clear-draft clears the
  draft without conflicting with provider conversation commands.

## 0.17.0 - 2026-11-01

### Changed

- Agent conversations are now fully native: the bundled web renderer is gone
  and messages, tools, code, tables, images and completed work draw directly
  with AppKit, so the pane opens instantly, uses less memory and no longer runs
  JavaScript.
- The app bundle is about 28 MB smaller without the web renderer's scripts,
  styles and fonts.

### Added

- Math in assistant messages is typeset natively: inline `$…$` and display
  `$$…$$` equations, fractions, roots, sums and integrals, matrices, cases,
  accents and the usual symbol sets, with Copy LaTeX on every equation.
- Mermaid diagrams render natively: flowcharts, state, sequence and class
  diagrams, pie charts, Gantt charts and XY charts, with a Diagram/Source
  toggle, Copy and an Expand view that zooms and pans.
- Code highlighting now covers more than 50 additional languages, including
  Java, Kotlin, C#, PHP, Haskell, Elixir, Terraform, GraphQL, diffs and logs,
  and recognizes the common Markdown fence names for each.
- Find in conversation (Cmd+F) with a match counter, Cmd+G / Shift+Cmd+G
  stepping and highlighted matches in messages, code, tables and plans.
- Select text in an assistant reply to Cite it into the composer, copy it with
  formatting, or copy its original Markdown; following a citation scrolls to
  the quote and highlights it.
- Proposed plans, todo lists, context compactions, errors and notices appear as
  native cards; plans can be copied, downloaded or saved into the workspace.
- Pull-request links show a native card with state, title and author, file
  links show size and modification date on hover, and Codex artifact templates
  offer a Use template button.
- Published HTML and MCP app documents show a native card with an isolated
  preview window, download and copy source.
- Images, videos and audio linked from assistant replies render as native tiles
  and collages with a zoomable gallery, and inline HTML such as `<br>`, `<kbd>`,
  `<sub>`/`<sup>`, anchors and right-to-left spans renders safely.
- Unclosed bold, italic, code and links no longer flash raw markers while a
  reply streams.
- File links offer Open in Editor, Open at Line, Preview, Reveal in Finder and
  Copy Path from their context menu, and @-mentions of other conversations
  render as chips that open that conversation.

## 0.16.0 - 2026-11-01

### Changed

- The selected sidebar card now has a Liquid Glass finish on macOS 26, with
  a frosted look on earlier versions.

## 0.15.0 - 2026-11-01

### Changed

- Working sessions in the sidebar now show an animated six-dot indicator.

## 0.14.1 - 2026-10-31

### Fixed

- Release validation now supports Macs without the optional SF Mono font installed.

## 0.14.0 - 2026-10-31

### Changed

- Agent conversations now render rich Markdown, tool activity, code, tables,
  images, and completed work in a unified conversation view.
- Agent conversations use macOS system fonts and the app's existing themes,
  with the same pane background as terminals.

### Added

- Conversation search, assistant quotations, recorded change previews, and
  richer file and media actions are available directly from agent messages.

### Fixed

- New agent tabs wait for their themed conversation before appearing, avoiding
  a white flash or a brief glimpse of the old empty state.
- Tool attachments remain scoped to their messages, and saving tool images
  no longer blocks other agent conversations.

## 0.13.0 - 2026-10-31

### Changed

- Agent logos in the sidebar are smaller and share the same proportions, so
  no logo looks oversized next to the others.

### Fixed

- Agent logos on dark or white tiles keep a visible edge on dark and light
  themes.
- The Grok logo shows on dark themes instead of a blank white tile.

## 0.12.0 - 2026-10-31

### Added

- The diff viewer colors code with the same syntax highlighting as the editor,
  in both unified and split views.

## 0.11.1 - 2026-10-31

### Fixed

- Host headings in the sidebar sit closer to their icons.

## 0.11.0 - 2026-10-31

### Changed

- When remote servers are configured, the sidebar groups terminals and projects
  under host headings, with extra space between hosts and globe icons for remotes.

## 0.10.0 - 2026-10-31

### Added

- Native Agent Tabs for Claude Code and Codex, with streaming responses,
  tool activity, permission controls, and conversations that resume when reopened.
- Agent composers support @ context, slash actions and skills, and file
  attachments through the picker, paste, or drag-and-drop.
- Model and reasoning choices load from the installed providers, with cached
  catalogs for offline use and a Refresh models action.
- Agent Tabs show provider-reported context usage and offer compact, themed
  model, reasoning, and access controls.

## 0.9.1 - 2026-10-30

### Fixed

- Check for Updates checks for the latest release even when an older update is
  already downloaded, and stale feeds never replace a newer pending update.

## 0.9.0 - 2026-10-30

### Removed

- The project menu no longer has Show Worktrees: a repository's worktrees are
  always listed under it, without the extra gap below them.

## 0.8.0 - 2026-10-30

### Added

- When a new version is downloaded, a card at the bottom of the sidebar offers
  to restart and update, says whether running terminals keep going, and lets
  you wait for them to end or update now.

### Changed

- Updating with an unsaved editor open now tells you to save or close it
  instead of doing nothing.

## 0.7.2 - 2026-10-30

### Fixed

- The window has the standard macOS shadow again instead of a heavy dark one,
  whatever the theme.

## 0.7.1 - 2026-10-30

### Fixed

- Releases no longer fail when a slow build machine makes a terminal speed
  check miss its time limit.

## 0.7.0 - 2026-10-30

### Changed

- Files and Source Control live in a right sidebar: their tabs, the shown
  one highlighted, and its toggle sit above the panel like the left
  sidebar's buttons, and once collapsed the toggle moves into the
  top-right pane and reopens the last tab.
- The Files and Source Control buttons left the left sidebar, and the
  panels no longer have their own close button.

### Fixed

- The Amend checkbox in Source Control no longer squeezes its label onto
  three lines.

## 0.6.0 - 2026-10-30

### Removed

- The Agents panel and the Agent Sessions panel are gone, with their
  shortcuts and menu items; running agents still show on the sidebar cards
  and pane headers.

## 0.5.0 - 2026-10-30

### Changed

- The command palette has a lighter surface, rounder corners, lighter
  section headers and outlined keycaps, and its Return and Actions buttons
  float in a glass capsule over the rows, which fade out beneath it.
- The command palette no longer dims the window behind it; a soft shadow
  lifts it off the window instead.
- The command palette opens lower in the window.

## 0.4.4 - 2026-10-30

### Fixed

- Creating a worktree from the New Worktree dialog no longer fails with
  “Worktree is already registered”.

## 0.4.3 - 2026-10-30

### Fixed

- Clicking a file in the Source Control panel opens its diff again, and
  clicking a group header collapses or expands it.

## 0.4.2 - 2026-10-30

### Fixed

- Releases no longer stop when an earlier version was already published.

## 0.4.1 - 2026-10-30

### Changed

- Every change pushed to Tab is released automatically as its own version,
  with these notes describing it.
- The Settings window has a fixed size and no longer resizes.

### Removed

- The voice settings: dictation always uses the system's language and speech
  model, and inserts what you said without pressing Return.
- The default window size setting: new windows open at 1200×800 points.
- The sidebar width, worktree expansion, unread indicator and worktree
  switcher order settings. Drag the sidebar's edge to resize it; the switcher
  lists the current worktree, then the most recently used.
- The agents panel settings. Show the panel with Command-Option-A or View →
  Toggle Agents Panel; it lists each agent by state.
- Editing settings files by hand: the Edit in… links, the Configuration files
  buttons and the Open Configuration action are gone. Change settings in the
  Settings window.
- AI actions: the AI settings page, Commit with AI, Create Pull Request with AI
  and the Source Control panel's Generate Commit Message button.
- Custom commands, with their Settings page, palette entries and shortcuts.

## 0.4.0 - 2026-10-30

### Added

- Settings has a Changelog page listing what changed in every version, with
  the installed one marked.

## 0.3.0 - 2026-10-30

### Changed

- Settings follows the app's light and dark themes.
- Every change to Tab now ships as a new version.

### Fixed

- Settings opens at the right size, with System Settings spacing.
- The app uses current macOS toolbars and controls instead of the
  compatibility look.
- The main window shows its traffic lights again.

## 0.2.1 - 2026-10-30

### Changed

- Settings is a native window like System Settings: search in the sidebar,
  one page per category, back and forward through visited pages and native
  controls on every page.
- Buttons, switches, pop-up menus, text and search fields across the app are
  native macOS controls that follow the system's appearance and focus.

### Fixed

- Releases no longer fail when a disk image is briefly busy while building.

## 0.2.0 - 2026-10-30

### Added

- First release of Tab, a native macOS terminal workspace: projects and
  worktrees in a sidebar, terminal tabs and splits, a command palette, the
  Files and Source Control panels, an editor and diff view, a built-in
  browser, agent sessions, remote servers, mobile access, voice dictation,
  AI commit and pull request drafting, backups and automatic updates.
- The `tab` command line tool and the `tabd` server, which keeps terminal
  sessions running when the app quits.
