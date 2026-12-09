import CryptoKit
import Foundation
import TabProtocol

/// The extension Tab hands Pi with `--extension <path>`. Pi runs it itself, inside its own
/// runtime, so `tabd` needs no Node: it only writes the source to its cache folder.
///
/// It gates tool calls on the conversation's access mode (`TAB_PI_ACCESS_MODE`), expands the
/// `$skill` chips a message carries, relabels images whose declared type disagrees with their
/// bytes, caps OpenRouter's output budget and says when Pi skipped an untrusted project's files.
enum PiExtensionSource {
    /// The variable that carries the access mode: `ask`, `auto` or `fullAccess`.
    static let accessModeVariable = "TAB_PI_ACCESS_MODE"
    /// The variable that names the extension's own file, so the extension knows its tools.
    static let pathVariable = "TAB_PI_EXTENSION_PATH"
    /// The largest output budget sent to OpenRouter.
    static let openRouterMaxTokens = 32_768
    /// The file name, versioned by the source's hash so an older Tab's copy is never reused.
    static var fileName: String {
        let digest = SHA256.hash(data: Data(source.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return "tab-pi-extension-\(digest).ts"
    }

    /// The access mode as the extension reads it.
    static func accessMode(_ mode: AgentAccessMode) -> String {
        switch mode {
        case .ask: "ask"
        case .standard: "auto"
        case .fullAccess: "fullAccess"
        }
    }

    /// Writes the source into `directory` unless an identical copy is already there, atomically,
    /// so a Pi starting meanwhile never reads half a file. Returns its path.
    @discardableResult
    static func install(in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(fileName)
        let data = Data(source.utf8)
        if let existing = try? Data(contentsOf: url), existing == data { return url }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// The folder the extension is cached in: `~/Library/Caches/Tab/pi`, or the temporary folder.
    static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Tab", isDirectory: true).appendingPathComponent("pi", isDirectory: true)
    }

    static let source = #"""
// Written by Tab. Pi loads it with --extension; edits are replaced on the next start.
import { stripFrontmatter, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import * as NodeFSP from "node:fs/promises";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const ACCESS_MODE_ENV = "TAB_PI_ACCESS_MODE";
const READ_ONLY_TOOLS = new Set(["read", "grep", "find", "ls"]);
const FILE_CHANGE_TOOLS = new Set(["edit", "write"]);
const OPENROUTER_MAX_TOKENS = 32768;

type AccessMode = "ask" | "auto" | "fullAccess";

function accessMode(): AccessMode {
  const value = process.env[ACCESS_MODE_ENV];
  return value === "ask" || value === "auto" || value === "fullAccess" ? value : "ask";
}

function isInside(root: string, target: string): boolean {
  return target !== root && target.startsWith(root.endsWith(NodePath.sep) ? root : root + NodePath.sep);
}

function resolveEditPath(input: string, cwd: string): string | undefined {
  let path = input;
  if (path.startsWith("@")) path = path.slice(1);
  if (path === "~") path = NodeOS.homedir();
  else if (path.startsWith("~/")) path = NodePath.join(NodeOS.homedir(), path.slice(2));
  if (path.startsWith("file://")) path = NodeURL.fileURLToPath(path);
  if (path.length === 0 || path.includes("\0")) return undefined;
  return NodePath.resolve(cwd, path);
}

// An edit counts as inside the workspace only when its real path, after every symlink, is.
// A hard-linked file could change a file outside, so it asks too.
async function isWorkspaceEdit(toolName: string, input: unknown, cwd: string): Promise<boolean> {
  if (typeof input !== "object" || input === null || !("path" in input)) return false;
  const raw = (input as { path?: unknown }).path;
  if (typeof raw !== "string" || !NodePath.isAbsolute(cwd)) return false;
  try {
    const root = await NodeFSP.realpath(process.cwd());
    if (cwd !== process.cwd() && (await NodeFSP.realpath(cwd)) !== root) return false;
    const target = resolveEditPath(raw, cwd);
    if (target === undefined || (!isInside(cwd, target) && !isInside(root, target))) return false;
    let candidate = target;
    for (;;) {
      const real = await NodeFSP.realpath(candidate).catch((error: NodeJS.ErrnoException) => {
        if (toolName === "write" && error.code === "ENOENT") return undefined;
        throw error;
      });
      if (real !== undefined) {
        if (candidate === target) {
          if (!isInside(root, real)) return false;
          const file = await NodeFSP.stat(real);
          return file.isFile() && file.nlink === 1;
        }
        return (real === root || isInside(root, real)) && (await NodeFSP.stat(real)).isDirectory();
      }
      // A dangling symlink exists even though realpath can't follow it.
      const exists = await NodeFSP.lstat(candidate).then(() => true, (error: NodeJS.ErrnoException) => {
        if (error.code === "ENOENT") return false;
        throw error;
      });
      const parent = NodePath.dirname(candidate);
      if (exists || parent === candidate) return false;
      candidate = parent;
    }
  } catch {
    return false;
  }
}

function summary(input: unknown): string {
  const text = typeof input === "string" ? input : JSON.stringify(input ?? {}, null, 2);
  return text.length > 4000 ? text.slice(0, 4000) + "\n…" : text;
}

function imageMimeType(data: string): string | undefined {
  const bytes = Buffer.from(data.slice(0, 24), "base64");
  const startsWith = (signature: readonly number[], offset = 0) =>
    signature.every((byte, index) => bytes[offset + index] === byte);
  if (startsWith([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return "image/png";
  if (startsWith([0xff, 0xd8, 0xff])) return "image/jpeg";
  if (startsWith([0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) || startsWith([0x47, 0x49, 0x46, 0x38, 0x39, 0x61])) return "image/gif";
  if (startsWith([0x52, 0x49, 0x46, 0x46]) && startsWith([0x57, 0x45, 0x42, 0x50], 8)) return "image/webp";
  return undefined;
}

export default function tabExtension(pi: ExtensionAPI) {
  // RPC mode has no trust prompt, so Pi skips an untrusted folder's own files. Say so once.
  let trustChecked = false;
  pi.on("before_agent_start", (_event, ctx) => {
    if (trustChecked) return;
    trustChecked = true;
    if (typeof ctx.isProjectTrusted !== "function" || ctx.isProjectTrusted()) return;
    if (process.argv.some((arg) => arg === "--no-approve" || arg === "-na")) return;
    ctx.ui.notify(
      `Pi didn't load this project's settings, extensions, skills or prompts because ${ctx.cwd} isn't trusted. ` +
        "Run pi in a terminal there and use /trust, or add --approve to Pi's arguments in Settings › Agents.",
      "warning",
    );
  });

  // Expands every $skill chip with the skill's own text. Pi expands only one leading /skill:.
  pi.on("input", async (event, ctx) => {
    if (!event.text.includes("$")) return;
    const commands = pi.getCommands().filter((command) => command.source === "skill");
    const seen = new Set<string>();
    const blocks: string[] = [];
    for (const match of event.text.matchAll(/(^|\s)\$([^\s]+)(?=\s|$)/g)) {
      const name = match[2];
      if (name === undefined || seen.has(name)) continue;
      const command = commands.find((candidate) => candidate.name === "skill:" + name);
      if (command === undefined) continue;
      seen.add(name);
      const path = command.sourceInfo.path;
      try {
        const body = stripFrontmatter(await NodeFSP.readFile(path, "utf8")).trim();
        blocks.push(`<skill name="${name}" location="${path}">\nReferences are relative to ${NodePath.dirname(path)}.\n\n${body}\n</skill>`);
      } catch {
        ctx.ui.notify(`Couldn't load the skill ${name} from ${path}.`, "error");
      }
    }
    if (blocks.length === 0) return;
    return { action: "transform", text: event.text + "\n\n" + blocks.join("\n\n"), images: event.images };
  });

  // An image labelled with the wrong type makes some providers refuse the whole request.
  pi.on("context", (event) => {
    let changed = false;
    const messages = event.messages.map((message) => {
      const content = (message as { content?: unknown }).content;
      if (!Array.isArray(content)) return message;
      let relabelled = false;
      const next = content.map((block) => {
        if (block?.type !== "image" || typeof block.data !== "string") return block;
        const mimeType = imageMimeType(block.data);
        if (mimeType === undefined || mimeType === block.mimeType) return block;
        relabelled = true;
        return { ...block, mimeType };
      });
      if (!relabelled) return message;
      changed = true;
      return { ...message, content: next };
    });
    if (changed) return { messages };
  });

  // OpenRouter can refuse a short conversation when Pi reserves nearly all of the context for output.
  pi.on("before_provider_request", (event, ctx) => {
    const payload = event.payload;
    if (ctx.model?.provider !== "openrouter" || typeof payload !== "object" || payload === null || Array.isArray(payload)) return;
    const replacement = { ...payload } as Record<string, unknown>;
    let changed = false;
    for (const key of ["max_tokens", "max_completion_tokens"]) {
      const limit = replacement[key];
      if (typeof limit === "number" && Number.isFinite(limit) && limit > OPENROUTER_MAX_TOKENS) {
        replacement[key] = OPENROUTER_MAX_TOKENS;
        changed = true;
      }
    }
    if (changed) return replacement;
  });

  const isBuiltinTool = (name: string) =>
    (pi.getAllTools?.() ?? []).some((tool) => tool.name === name && tool.sourceInfo?.source === "builtin");

  // Pi leaves permissions to extensions. Tab asks through Pi's own confirm dialog, which
  // reaches Tab as an extension UI request.
  pi.on("tool_call", async (event, ctx) => {
    const mode = accessMode();
    if (mode === "fullAccess") return;
    const { toolName, input } = event;
    if (READ_ONLY_TOOLS.has(toolName) && isBuiltinTool(toolName)) return;
    if (mode === "auto" && FILE_CHANGE_TOOLS.has(toolName) && isBuiltinTool(toolName) &&
      (await isWorkspaceEdit(toolName, input, ctx.cwd))) return;
    const approved = await ctx.ui.confirm(`Allow ${toolName}?`, summary(input), { signal: ctx.signal });
    if (!approved) return { block: true, reason: `${toolName} was declined in Tab.` };
  });
}
"""#
}
