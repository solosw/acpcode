import { readdirSync, readFileSync, realpathSync, lstatSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join } from "node:path";
import { formatForeignBriefBody } from "@baocode/kernel-sdk";
import type { ForeignBrief, ForeignBriefCommand, KernelCommand } from "@baocode/kernel-sdk";
import type { AcpLaunchSpec } from "./types.ts";

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown> : {};
}

function enabled(value: unknown): boolean {
  return value === true || (value != null && typeof value === "object" && !Array.isArray(value));
}

function markdown(raw: string) {
  const text = raw.replace(/^\uFEFF/, "");
  const front = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/.exec(text);
  const body = text.slice(front?.[0].length ?? 0).trim();
  let fields: Record<string, unknown> = {};
  if (front) {
    try { fields = record(Bun.YAML.parse(front[1]!)); } catch { /* Plain Markdown. */ }
  }
  return { body, fields };
}

function configDir(raw: string | undefined, spec: AcpLaunchSpec) {
  if (!raw?.trim()) return;
  const name = raw.trim().replace(/^~[\\/]/, () => (spec.env?.HOME || homedir()) + "/");
  if (!isAbsolute(name)) return;
  try {
    const dir = realpathSync(name);
    if (dirname(dir) !== dir) return dir;
  } catch { /* The directory may not have been created yet. */ }
}

// Only expose individual rule files and enabled skill folders, never the
// whole configuration directory. Traversal does not follow symlinks.
function* definitions(dir: string, skills: boolean): Generator<string> {
  let entries;
  try {
    entries = readdirSync(dir, { withFileTypes: true });
  } catch { return; }
  for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
    if (entry.name.startsWith(".")) continue;
    const path = join(dir, entry.name);
    if (entry.isSymbolicLink()) continue;
    if (entry.isDirectory()) {
      if (!skills) yield* definitions(path, false);
      else {
        const file = join(path, "SKILL.md");
        try { if (lstatSync(file).isFile()) yield file; } catch { /* No skill. */ }
      }
    } else if (!skills && entry.isFile() && /\.md$/i.test(entry.name)) yield path;
  }
}

export function agentBrief(
  brief: ForeignBrief,
  spec: AcpLaunchSpec,
  switches: Record<string, unknown> | undefined,
): ForeignBrief {
  if (brief.ownPrompt) return brief;
  const files = [...brief.files];
  const skills = [...brief.skills];
  const commands = [...(brief.commands ?? [])];
  const known = new Set([...skills, ...commands].map((s) => s.name));
  const disabled = switches?.["claudeCode.disabledSkills"];
  const rulesDir = configDir(spec.rulesDirectory, spec);
  const skillsDir = configDir(spec.skillsDirectory, spec);
  if (rulesDir) {
    for (const path of definitions(rulesDir, false)) {
      if (files.some((f) => f.path === path)) continue;
      let raw;
      try { raw = readFileSync(path, "utf8"); } catch { continue; }
      const { body, fields } = markdown(raw);
      const globs = fields.paths ?? fields.globs;
      const text = globs ? "Applies to: " + String(globs) + "\nRead this file when working on matching files." : body;
      if (text) files.push({ path, type: "rule", text });
    }
  }
  if (skillsDir) {
    for (const path of definitions(skillsDir, true)) {
      let raw;
      try { raw = readFileSync(path, "utf8"); } catch { continue; }
      const { fields, body } = markdown(raw);
      const name = typeof fields.name === "string" && fields.name.trim() ? fields.name.trim() : basename(dirname(path));
      if (known.has(name) || (Array.isArray(disabled) && disabled.includes(name))) continue;
      known.add(name);
      const description = typeof fields.description === "string" ? fields.description : body.split("\n")[0] ?? "";
      if (!/^(true|yes|1)$/i.test(String(fields["disable-model-invocation"]))) {
        skills.push({ name, path, description, text: "- " + name + ": " + description + " (SKILL.md: " + path + ")" });
      }
      if (!/^(false|no|0)$/i.test(String(fields["user-invocable"]))) {
        commands.push({ name, path, description, isSkill: true, argumentHint: String(fields["argument-hint"] ?? "") });
      }
    }
  }
  return { ...brief, files, skills, commands };
}

export function systemPrompt(brief: ForeignBrief, caps: Record<string, unknown>, warn: (message: string) => void) {
  const v1 = record(caps.sessionCapabilities);
  const raw = "systemPrompt" in v1 ? v1.systemPrompt : record(caps.session).systemPrompt;
  const config = record(raw);
  const replace = enabled(record(config.mode).override) || config.override === true;
  const custom = brief.ownPrompt || !!brief.coreOverride;
  if (!enabled(raw)) {
    if (custom || brief.coreAppend) warn("This ACP agent does not support systemPrompt. Custom system prompt settings were not applied.");
    return;
  }
  if (custom && !replace) {
    warn(brief.ownPrompt
      ? "This ACP agent does not support replacing its system prompt. Custom instructions were appended instead."
      : "This ACP agent does not support replacing its system prompt. The custom replacement was not applied.");
  }
  const body = formatForeignBriefBody(brief);
  const core = brief.ownPrompt ? undefined : replace && brief.coreOverride ? brief.coreOverride : brief.coreAppend;
  const text = [core && !body?.includes(core) ? core : null, body].filter(Boolean).join("\n\n");
  if (text) return { mode: custom && replace ? "override" : "append", content: [{ type: "text", text }] };
}

export function mergeCommands(agent: KernelCommand[], brief?: ForeignBrief): KernelCommand[] {
  const commands = new Map(agent.map((c) => [c.name, c]));
  if (!brief?.ownPrompt) {
    for (const { name, description, argumentHint, isSkill, path } of brief?.commands ?? []) {
      if (!commands.has(name)) commands.set(name, { name, description, argumentHint, isSkill, filePath: path });
    }
  }
  return [...commands.values()];
}

function expand(command: ForeignBriefCommand, args: string, sessionId: string, read: (path: string) => string) {
  const base = dirname(command.path);
  let text: string;
  try { text = markdown(read(command.path)).body; } catch {
    return "Follow the instructions in " + command.path + " for /" + command.name + (args ? "\n\nARGUMENTS: " + args : "");
  }
  const words = [...args.matchAll(/"([^"]*)"|'([^']*)'|(\S+)/g)].map((m) => m[1] ?? m[2] ?? m[3]);
  let used = false;
  text = text.replace(/\$\{CLAUDE_(PLUGIN_ROOT|SKILL_DIR|SESSION_ID)\}|\$ARGUMENTS(?:\[(\d+)\])?|\$(\d+)/g,
    (token, field, index, ordinal) => {
      if (field === "SESSION_ID") return sessionId;
      if (field === "SKILL_DIR") return base;
      if (field === "PLUGIN_ROOT") return command.pluginRoot ?? token;
      used = true;
      if (index !== undefined) return words[Number(index)] ?? "";
      if (ordinal !== undefined) return words[Number(ordinal) - 1] ?? "";
      return args;
    });
  if (args && !used) text += "\n\nARGUMENTS: " + args;
  return command.isSkill ? "Base directory for this skill: " + base + "\n\n" + text : text;
}

export function promptBlocks(
  text: string, agent: KernelCommand[], brief: ForeignBrief | undefined,
  caps: Record<string, unknown>, sessionId: string, read: (path: string) => string,
) {
  const prompt = record(record(caps.session).prompt);
  const skill = "skill" in prompt ? prompt.skill : record(caps.promptCapabilities).skill;
  const inline = enabled(record(skill).inline);
  const blocks: Record<string, string>[] = [];
  const plain = (value: string) => [{ type: "text", text: value }];
  const slash = /^\s*\/(\S+)(?:\s+([\s\S]*))?$/.exec(text);
  if (slash) {
    const name = slash[1]!;
    const args = slash[2]?.trim() ?? "";
    const native = agent.find((c) => c.name === name);
    if (native) {
      if (!native.isSkill || !enabled(skill)) return plain(text);
      blocks.push({ type: "skill", name });
      text = args;
      if (!text) return blocks;
    } else if (!brief?.ownPrompt) {
      const command = brief?.commands?.find((c) => c.name === name);
      if (command) return plain(expand(command, args, sessionId, read));
    }
  }
  let start = 0;
  if (inline) {
    for (const m of text.matchAll(/(^|\s)\/(\S+)(?=$|\s)/g)) {
      const name = m[2]!;
      if (!agent.some((c) => c.isSkill && c.name === name)) continue;
      const prefix = text.slice(start, m.index + m[1]!.length);
      if (prefix.trim()) blocks.push(...plain(prefix));
      blocks.push({ type: "skill", name });
      start = m.index + m[0].length;
    }
  }
  if (start === 0 || text.slice(start).trim()) blocks.push(...plain(text.slice(start)));
  return blocks;
}
