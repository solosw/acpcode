// @bun
// acp/src/client.ts
import { resolveSpawnCommand } from "@baocode/kernel-sdk";
var ACP_CLOSED_CODE = -32099;
var ACP_TIMEOUT_CODE = -32098;
var ACP_METHOD_NOT_FOUND = -32601;
var ACP_INVALID_PARAMS = -32602;
var ACP_INTERNAL_ERROR = -32603;

class AcpError extends Error {
  code;
  data;
  constructor(code, message, data) {
    super(message);
    this.code = code;
    this.data = data;
    this.name = "AcpError";
  }
  get closed() {
    return this.code === ACP_CLOSED_CODE;
  }
}
function cleanEnv(env) {
  if (!env)
    return;
  const out = {};
  for (const [k, v] of Object.entries(env)) {
    if (v !== undefined)
      out[k] = v;
  }
  return out;
}
function asRecord(value) {
  if (value && typeof value === "object" && !Array.isArray(value)) {
    return value;
  }
  return {};
}
async function readStreamLines(stream, onLine) {
  const reader = stream.getReader();
  const decoder = new TextDecoder("utf-8");
  const parts = [];
  const flush = (tail) => {
    if (parts.length === 0)
      return onLine(tail);
    if (tail.length > 0)
      parts.push(tail);
    onLine(parts.splice(0).join(""));
  };
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done)
        break;
      const text = decoder.decode(value, { stream: true });
      let start = 0;
      let idx = text.indexOf(`
`);
      while (idx !== -1) {
        flush(text.slice(start, idx));
        start = idx + 1;
        idx = text.indexOf(`
`, start);
      }
      if (start < text.length)
        parts.push(text.slice(start));
    }
    const tail = decoder.decode();
    if (parts.length > 0 || tail.length > 0)
      flush(tail);
  } catch {} finally {
    reader.releaseLock();
  }
}

class AcpClient {
  proc;
  stdin;
  pending = new Map;
  stderrLines = [];
  maxStderrLines;
  defaultTimeoutMs;
  onRequest;
  onNotification;
  rawNotificationListeners = new Set;
  onLog;
  exitListeners = new Set;
  nextId = 0;
  _closed = false;
  _exitCode = null;
  closePromise = null;
  exited;
  constructor(options) {
    this.maxStderrLines = options.maxStderrLines ?? 200;
    this.defaultTimeoutMs = options.defaultTimeoutMs ?? 60000;
    this.onRequest = options.onRequest;
    this.onNotification = options.onNotification;
    if (options.onRawNotification) {
      this.rawNotificationListeners.add(options.onRawNotification);
    }
    this.onLog = options.onLog;
    const spawnSpec = resolveSpawnCommand(options.command, options.args, {
      env: options.env
    });
    this.proc = Bun.spawn([spawnSpec.command, ...spawnSpec.args], {
      cwd: options.cwd,
      env: cleanEnv(options.env),
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      windowsHide: true
    });
    if (!this.proc.stdin || typeof this.proc.stdin === "number") {
      throw new Error("Failed to open piped stdin for ACP process");
    }
    this.stdin = this.proc.stdin;
    const stdoutDone = this.proc.stdout && typeof this.proc.stdout !== "number" ? this.readStdout(this.proc.stdout) : Promise.resolve();
    const stderrDone = this.proc.stderr && typeof this.proc.stderr !== "number" ? this.readStderr(this.proc.stderr) : Promise.resolve();
    this.exited = this.proc.exited.then(async (code) => {
      await Promise.allSettled([stdoutDone, stderrDone]);
      this._exitCode = code;
      this.markClosed(`ACP process exited with code ${code}`);
      const tail = this.getStderr();
      for (const listener of [...this.exitListeners]) {
        try {
          listener(code, tail);
        } catch {}
      }
      this.exitListeners.clear();
      return code;
    });
  }
  get closed() {
    return this._closed;
  }
  get isClosed() {
    return this._closed;
  }
  get pid() {
    return this.proc.pid;
  }
  onRawNotification(cb) {
    this.rawNotificationListeners.add(cb);
    return () => {
      this.rawNotificationListeners.delete(cb);
    };
  }
  onExit(cb) {
    if (this._exitCode !== null) {
      cb(this._exitCode, this.getStderr());
      return () => {};
    }
    this.exitListeners.add(cb);
    return () => {
      this.exitListeners.delete(cb);
    };
  }
  getStderrLines() {
    return [...this.stderrLines];
  }
  getStderr() {
    return this.stderrLines.join(`
`).trim();
  }
  stderrTail(maxLines = 40) {
    if (maxLines <= 0 || this.stderrLines.length === 0)
      return "";
    return this.stderrLines.slice(-maxLines).join(`
`).trim();
  }
  request(method, params = {}, opts) {
    if (this._closed) {
      return Promise.reject(new AcpError(ACP_CLOSED_CODE, "ACP process is closed"));
    }
    const id = ++this.nextId;
    const timeoutMs = opts?.timeoutMs !== undefined ? opts.timeoutMs : this.defaultTimeoutMs;
    return new Promise((resolvePromise, rejectPromise) => {
      let timer;
      if (timeoutMs > 0) {
        timer = setTimeout(() => {
          this.pending.delete(id);
          rejectPromise(new AcpError(ACP_TIMEOUT_CODE, `ACP request "${method}" timed out after ${timeoutMs}ms`));
        }, timeoutMs);
      }
      this.pending.set(id, {
        method,
        resolve: resolvePromise,
        reject: rejectPromise,
        timer
      });
      try {
        this.writeFrame({ jsonrpc: "2.0", id, method, params });
      } catch (err) {
        if (timer)
          clearTimeout(timer);
        this.pending.delete(id);
        rejectPromise(new AcpError(ACP_CLOSED_CODE, `Failed to send "${method}": ${String(err)}`));
      }
    });
  }
  notify(method, params = {}) {
    if (this._closed)
      return;
    try {
      this.writeFrame({ jsonrpc: "2.0", method, params });
    } catch {}
  }
  close(graceMs = 1500) {
    if (this.closePromise)
      return this.closePromise;
    this.markClosed("ACP client closed");
    this.closePromise = (async () => {
      try {
        await this.stdin.end?.();
      } catch {}
      if (this._exitCode !== null)
        return;
      try {
        this.proc.kill("SIGTERM");
      } catch {}
      const waitWithTimeout = async (ms) => {
        let timer;
        try {
          return await Promise.race([
            this.exited.then(() => true),
            new Promise((r) => {
              timer = setTimeout(() => r(false), ms);
            })
          ]);
        } finally {
          if (timer !== undefined)
            clearTimeout(timer);
        }
      };
      const exitedInTime = await waitWithTimeout(graceMs);
      if (!exitedInTime && this._exitCode === null) {
        try {
          this.proc.kill("SIGKILL");
        } catch {}
        await waitWithTimeout(500);
      }
    })();
    return this.closePromise;
  }
  writeFrame(message) {
    const line = `${JSON.stringify(message)}
`;
    this.stdin.write(line);
    this.stdin.flush?.();
  }
  pushStderr(line) {
    const clean = line.endsWith("\r") ? line.slice(0, -1) : line;
    if (clean.length === 0)
      return;
    this.stderrLines.push(clean);
    if (this.stderrLines.length > this.maxStderrLines) {
      this.stderrLines.splice(0, this.stderrLines.length - this.maxStderrLines);
    }
  }
  async readStderr(stream) {
    await readStreamLines(stream, (line) => this.pushStderr(line));
  }
  async readStdout(stream) {
    await readStreamLines(stream, (line) => this.handleLine(line));
  }
  handleLine(rawLine) {
    const line = rawLine.endsWith("\r") ? rawLine.slice(0, -1) : rawLine;
    const trimmed = line.trim();
    if (!trimmed)
      return;
    if (!trimmed.startsWith("{")) {
      this.pushStderr(trimmed);
      this.onLog?.("debug", `[acp stdout] ${trimmed}`);
      return;
    }
    let parsed;
    try {
      parsed = JSON.parse(trimmed);
    } catch {
      this.pushStderr(trimmed);
      this.onLog?.("debug", `[acp stdout malformed] ${trimmed}`);
      return;
    }
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed))
      return;
    const msg = parsed;
    const method = msg.method;
    const id = msg.id;
    if (typeof method === "string") {
      const params = asRecord(msg.params);
      if (id === undefined || id === null) {
        try {
          this.onNotification?.(method, params);
        } catch (err) {
          this.onLog?.("warn", `ACP notification handler failed for "${method}": ${String(err)}`);
        }
        for (const listener of [...this.rawNotificationListeners]) {
          try {
            listener(method, params);
          } catch (err) {
            this.onLog?.("warn", `ACP raw notification listener failed for "${method}": ${String(err)}`);
          }
        }
      } else if (typeof id === "string" || typeof id === "number") {
        this.answerServerRequest(id, method, params);
      }
      return;
    }
    if (typeof id !== "number")
      return;
    const entry = this.pending.get(id);
    if (!entry)
      return;
    this.pending.delete(id);
    if (entry.timer)
      clearTimeout(entry.timer);
    if (msg.error && typeof msg.error === "object") {
      const errObj = asRecord(msg.error);
      const code = typeof errObj.code === "number" ? errObj.code : ACP_INTERNAL_ERROR;
      const message = typeof errObj.message === "string" ? errObj.message : "ACP error";
      entry.reject(new AcpError(code, message, errObj.data));
      return;
    }
    entry.resolve(asRecord(msg.result));
  }
  async answerServerRequest(id, method, params) {
    let reply;
    if (!this.onRequest) {
      reply = {
        error: {
          code: ACP_METHOD_NOT_FOUND,
          message: `Unsupported client method: ${method}`
        }
      };
    } else {
      try {
        const result = await this.onRequest(method, params);
        reply = { result: result ?? null };
      } catch (err) {
        if (err instanceof AcpError) {
          reply = {
            error: {
              code: err.code,
              message: err.message,
              ...err.data !== undefined ? { data: err.data } : {}
            }
          };
        } else {
          reply = {
            error: {
              code: ACP_INTERNAL_ERROR,
              message: err instanceof Error ? err.message : String(err)
            }
          };
        }
      }
    }
    if (this._closed)
      return;
    try {
      this.writeFrame({ jsonrpc: "2.0", id, ...reply });
    } catch {}
  }
  markClosed(reason) {
    if (this._closed)
      return;
    this._closed = true;
    const error = new AcpError(ACP_CLOSED_CODE, reason);
    for (const [id, entry] of this.pending) {
      if (entry.timer)
        clearTimeout(entry.timer);
      entry.reject(error);
      this.pending.delete(id);
    }
  }
}

// acp/src/index.ts
import { formatForeignBriefReminder as formatForeignBriefReminder2 } from "@baocode/kernel-sdk";

// acp/src/bridge.ts
import {
  lstatSync as lstatSync2,
  mkdirSync,
  readFileSync as readFileSync2,
  readlinkSync,
  realpathSync as realpathSync2,
  writeFileSync
} from "fs";
import {
  basename as basename2,
  dirname as dirname2,
  isAbsolute as isAbsolute3,
  join as join2,
  relative,
  resolve,
  sep
} from "path";
import process2 from "process";
import { fileURLToPath } from "url";

// acp/src/prompt.ts
import { readdirSync, readFileSync, realpathSync, lstatSync } from "fs";
import { homedir } from "os";
import { basename, dirname, isAbsolute, join } from "path";
import { formatForeignBriefBody } from "@baocode/kernel-sdk";
function record(value) {
  return value && typeof value === "object" && !Array.isArray(value) ? value : {};
}
function enabled(value) {
  return value === true || value != null && typeof value === "object" && !Array.isArray(value);
}
function markdown(raw) {
  const text = raw.replace(/^\uFEFF/, "");
  const front = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/.exec(text);
  const body = text.slice(front?.[0].length ?? 0).trim();
  let fields = {};
  if (front) {
    try {
      fields = record(Bun.YAML.parse(front[1]));
    } catch {}
  }
  return { body, fields };
}
function configDir(raw, spec) {
  if (!raw?.trim())
    return;
  const name = raw.trim().replace(/^~[\\/]/, () => (spec.env?.HOME || homedir()) + "/");
  if (!isAbsolute(name))
    return;
  try {
    const dir = realpathSync(name);
    if (dirname(dir) !== dir)
      return dir;
  } catch {}
}
function* definitions(dir, skills) {
  let entries;
  try {
    entries = readdirSync(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
    if (entry.name.startsWith("."))
      continue;
    const path = join(dir, entry.name);
    if (entry.isSymbolicLink())
      continue;
    if (entry.isDirectory()) {
      if (!skills)
        yield* definitions(path, false);
      else {
        const file = join(path, "SKILL.md");
        try {
          if (lstatSync(file).isFile())
            yield file;
        } catch {}
      }
    } else if (!skills && entry.isFile() && /\.md$/i.test(entry.name))
      yield path;
  }
}
function agentBrief(brief, spec, switches) {
  if (brief.ownPrompt)
    return brief;
  const files = [...brief.files];
  const skills = [...brief.skills];
  const commands = [...brief.commands ?? []];
  const known = new Set([...skills, ...commands].map((s) => s.name));
  const disabled = switches?.["claudeCode.disabledSkills"];
  const rulesDir = configDir(spec.rulesDirectory, spec);
  const skillsDir = configDir(spec.skillsDirectory, spec);
  if (rulesDir) {
    for (const path of definitions(rulesDir, false)) {
      if (files.some((f) => f.path === path))
        continue;
      let raw;
      try {
        raw = readFileSync(path, "utf8");
      } catch {
        continue;
      }
      const { body, fields } = markdown(raw);
      const globs = fields.paths ?? fields.globs;
      const text = globs ? "Applies to: " + String(globs) + `
Read this file when working on matching files.` : body;
      if (text)
        files.push({ path, type: "rule", text });
    }
  }
  if (skillsDir) {
    for (const path of definitions(skillsDir, true)) {
      let raw;
      try {
        raw = readFileSync(path, "utf8");
      } catch {
        continue;
      }
      const { fields, body } = markdown(raw);
      const name = typeof fields.name === "string" && fields.name.trim() ? fields.name.trim() : basename(dirname(path));
      if (known.has(name) || Array.isArray(disabled) && disabled.includes(name))
        continue;
      known.add(name);
      const description = typeof fields.description === "string" ? fields.description : body.split(`
`)[0] ?? "";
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
function systemPrompt(brief, caps, warn) {
  const v1 = record(caps.sessionCapabilities);
  const raw = "systemPrompt" in v1 ? v1.systemPrompt : record(caps.session).systemPrompt;
  const config = record(raw);
  const replace = enabled(record(config.mode).override) || config.override === true;
  const custom = brief.ownPrompt || !!brief.coreOverride;
  if (!enabled(raw)) {
    if (custom || brief.coreAppend)
      warn("This ACP agent does not support systemPrompt. Custom system prompt settings were not applied.");
    return;
  }
  if (custom && !replace) {
    warn(brief.ownPrompt ? "This ACP agent does not support replacing its system prompt. Custom instructions were appended instead." : "This ACP agent does not support replacing its system prompt. The custom replacement was not applied.");
  }
  const body = formatForeignBriefBody(brief);
  const core = brief.ownPrompt ? undefined : replace && brief.coreOverride ? brief.coreOverride : brief.coreAppend;
  const text = [core && !body?.includes(core) ? core : null, body].filter(Boolean).join(`

`);
  if (text)
    return { mode: custom && replace ? "override" : "append", content: [{ type: "text", text }] };
}
function mergeCommands(agent, brief) {
  const commands = new Map(agent.map((c) => [c.name, c]));
  if (!brief?.ownPrompt) {
    for (const { name, description, argumentHint, isSkill, path } of brief?.commands ?? []) {
      if (!commands.has(name))
        commands.set(name, { name, description, argumentHint, isSkill, filePath: path });
    }
  }
  return [...commands.values()];
}
function expand(command, args, sessionId, read) {
  const base = dirname(command.path);
  let text;
  try {
    text = markdown(read(command.path)).body;
  } catch {
    return "Follow the instructions in " + command.path + " for /" + command.name + (args ? `

ARGUMENTS: ` + args : "");
  }
  const words = [...args.matchAll(/"([^"]*)"|'([^']*)'|(\S+)/g)].map((m) => m[1] ?? m[2] ?? m[3]);
  let used = false;
  text = text.replace(/\$\{CLAUDE_(PLUGIN_ROOT|SKILL_DIR|SESSION_ID)\}|\$ARGUMENTS(?:\[(\d+)\])?|\$(\d+)/g, (token, field, index, ordinal) => {
    if (field === "SESSION_ID")
      return sessionId;
    if (field === "SKILL_DIR")
      return base;
    if (field === "PLUGIN_ROOT")
      return command.pluginRoot ?? token;
    used = true;
    if (index !== undefined)
      return words[Number(index)] ?? "";
    if (ordinal !== undefined)
      return words[Number(ordinal) - 1] ?? "";
    return args;
  });
  if (args && !used)
    text += `

ARGUMENTS: ` + args;
  return command.isSkill ? "Base directory for this skill: " + base + `

` + text : text;
}
function promptBlocks(text, agent, brief, caps, sessionId, read) {
  const prompt = record(record(caps.session).prompt);
  const skill = "skill" in prompt ? prompt.skill : record(caps.promptCapabilities).skill;
  const inline = enabled(record(skill).inline);
  const blocks = [];
  const plain = (value) => [{ type: "text", text: value }];
  const slash = /^\s*\/(\S+)(?:\s+([\s\S]*))?$/.exec(text);
  if (slash) {
    const name = slash[1];
    const args = slash[2]?.trim() ?? "";
    const native = agent.find((c) => c.name === name);
    if (native) {
      if (!native.isSkill || !enabled(skill))
        return plain(text);
      blocks.push({ type: "skill", name });
      text = args;
      if (!text)
        return blocks;
    } else if (!brief?.ownPrompt) {
      const command = brief?.commands?.find((c) => c.name === name);
      if (command)
        return plain(expand(command, args, sessionId, read));
    }
  }
  let start = 0;
  if (inline) {
    for (const m of text.matchAll(/(^|\s)\/(\S+)(?=$|\s)/g)) {
      const name = m[2];
      if (!agent.some((c) => c.isSkill && c.name === name))
        continue;
      const prefix = text.slice(start, m.index + m[1].length);
      if (prefix.trim())
        blocks.push(...plain(prefix));
      blocks.push({ type: "skill", name });
      start = m.index + m[0].length;
    }
  }
  if (start === 0 || text.slice(start).trim())
    blocks.push(...plain(text.slice(start)));
  return blocks;
}

// acp/src/bridge.ts
import {
  findExecutable,
  formatForeignBriefReminder,
  parseCliArgs,
  parseUnifiedDiff,
  resolveSessionMcpServers,
  resolveSpawnCommand as resolveSpawnCommand2,
  splitPath
} from "@baocode/kernel-sdk";

// acp/src/subagents.ts
function str(value) {
  return typeof value === "string" ? value : undefined;
}

class AcpSubagents {
  emit;
  publishTasks;
  text;
  flushRoot;
  hiddenReplay;
  tasks = new Map;
  agents = new Map;
  sessions = new Map;
  parents = new Map;
  messages = new Map;
  nextId = 0;
  constructor(emit, publishTasks, text, flushRoot, hiddenReplay) {
    this.emit = emit;
    this.publishTasks = publishTasks;
    this.text = text;
    this.flushRoot = flushRoot;
    this.hiddenReplay = hiddenReplay;
  }
  get hasActiveSession() {
    return [...this.sessions.values()].some((s) => s.active);
  }
  hasSession(id) {
    const child = this.sessions.get(id);
    return !!child && !child.closed;
  }
  hasParent(id) {
    return !!id && this.parents.has(id);
  }
  ensure(id) {
    let agent = this.agents.get(id);
    if (!agent) {
      agent = {
        item: { t: "agent", id, description: "Subagent", status: "running", startedAt: Date.now() },
        children: new Map
      };
      this.agents.set(id, agent);
    }
    return agent;
  }
  publish(id) {
    const visited = new Set;
    while (!visited.has(id)) {
      visited.add(id);
      const agent = this.ensure(id);
      const item = { ...agent.item, children: [...agent.children.values()] };
      this.tasks.set(id, {
        id,
        toolUseId: id,
        description: item.description,
        kind: "agent",
        status: item.status,
        startedAt: item.startedAt,
        background: true,
        stoppable: false,
        summary: item.result ?? item.activity
      });
      if (!agent.parent) {
        if (!this.hiddenReplay())
          this.emit.agent(id, item);
        break;
      }
      id = agent.parent;
      this.ensure(id).children.set(item.id, item);
    }
    if (!this.hiddenReplay())
      this.publishTasks();
  }
  status(agent, status) {
    const prev = agent.item;
    const running = status === "running";
    agent.item = {
      ...prev,
      status,
      startedAt: running && prev.status !== status ? Date.now() : prev.startedAt,
      duration: running ? undefined : prev.duration ?? Date.now() - prev.startedAt
    };
    agent.stream = undefined;
  }
  interrupt() {
    for (const child of this.sessions.values())
      child.active = false;
    for (const [id, agent] of this.agents) {
      if (agent.item.status !== "running")
        continue;
      this.status(agent, "failed");
      this.publish(id);
    }
  }
  reset() {
    this.sessions.clear();
    this.agents.clear();
    this.messages.clear();
    this.parents.clear();
    this.tasks.clear();
  }
  state(child, state) {
    const snapshot = state;
    child.active = snapshot?.state === "running" || snapshot?.state === "requires_action";
    const status = snapshot?.state === "idle" ? ["cancelled", "error", "refusal"].includes(String(snapshot.stopReason)) ? "failed" : "succeeded" : "running";
    child.userMessageId = undefined;
    this.status(this.ensure(child.id), status);
  }
  announce(root, parent, kind, update) {
    const standard = kind === "subagent_update";
    const session = str(standard ? update.sessionId : update.subagentSessionId);
    if (!session || session === root || session === parent)
      return;
    let child = this.sessions.get(session);
    if (child && (child.parent !== parent || child.closed))
      return;
    if (kind === "subagent_state_update") {
      if (!child || !["completed", "cancelled", "failed", "disconnected"].includes(String(update.state)))
        return;
      child.closed = true;
      child.active = false;
      this.status(this.ensure(child.id), update.state === "completed" ? "succeeded" : "failed");
      this.publish(child.id);
      return;
    }
    if (!child) {
      child = { parent, id: "acp_session_" + JSON.stringify(session), active: !standard };
      this.sessions.set(session, child);
      this.ensure(child.id).parent = this.sessions.get(parent)?.id;
    }
    const agent = this.ensure(child.id);
    if (standard) {
      if ("title" in update)
        child.title = str(update.title);
      if ("description" in update)
        child.description = str(update.description);
      if ("state" in update)
        this.state(child, update.state);
    } else {
      child.title = str(update.name) ?? child.title;
      if (!child.hasPrompt)
        agent.item.prompt = str(update.task) ?? agent.item.prompt;
    }
    agent.item.description = child.title ?? child.description ?? "Subagent";
    agent.item.activity = child.description;
    this.publish(child.id);
  }
  message(session, child, update, chunk) {
    const id = str(update.messageId);
    if (!id)
      return;
    const key = "acp_session_message_" + JSON.stringify([session, id]);
    const message = this.messages.get(key) ?? { text: "" };
    message.sender = str(update.senderSessionId) ?? message.sender;
    message.recipient = str(update.recipientSessionId) ?? message.recipient;
    if (chunk)
      message.text += this.text(update.content);
    else if ("content" in update)
      message.text = this.text(update.content);
    this.messages.set(key, message);
    const item = message.sender === session ? { t: "text", text: message.text } : message.recipient === session ? { t: "user", text: message.text } : { t: "notice", kind: "info", text: message.text };
    if (!child) {
      if (this.hiddenReplay())
        return;
      this.flushRoot();
      this.emit.itemUpserted(key, item);
      return;
    }
    const agent = this.ensure(child.id);
    agent.stream = undefined;
    agent.children.set(key, item);
    if (item.t === "user") {
      child.hasPrompt = true;
      agent.item.prompt = undefined;
    }
    this.publish(child.id);
  }
  dialogue(id, kind, update) {
    const text = this.text(update.content ?? update.text);
    if (!text)
      return;
    const agent = this.ensure(id);
    if (kind === "user_message_chunk") {
      agent.stream = undefined;
      agent.prompt = (agent.prompt ?? "") + text;
      agent.item.prompt = agent.prompt;
    } else {
      const t = kind === "agent_thought_chunk" ? "thinking" : "text";
      const messageId = str(update.messageId);
      const stream = agent.stream;
      const previous = stream && agent.children.get(stream.key);
      if (stream && previous?.t === t && (!messageId || !stream.messageId || messageId === stream.messageId)) {
        stream.messageId ??= messageId;
        agent.children.set(stream.key, { ...previous, text: previous.text + text });
      } else {
        agent.stream = { key: "acp_child_" + ++this.nextId, messageId };
        agent.children.set(agent.stream.key, t === "text" ? { t, text } : { t, text, startedAt: Date.now() });
      }
    }
    this.publish(id);
  }
  route(root, session, kind, update, tool) {
    const child = session ? this.sessions.get(session) : undefined;
    if (child?.closed || root && session && root !== session && !child)
      return true;
    if (kind === "subagent_update" || kind === "subagent_spawned" || kind === "subagent_state_update") {
      if (session)
        this.announce(root, session, kind, update);
      return true;
    }
    if (kind === "session_message" || kind === "session_message_chunk") {
      if (session)
        this.message(session, child, update, kind === "session_message_chunk");
      return true;
    }
    if (child && session) {
      if (kind === "state_update") {
        this.state(child, typeof update.state === "string" ? update : update.state);
        this.publish(child.id);
        return true;
      }
      if (kind === "user_message_chunk") {
        child.userMessageId = str(update.messageId) ?? child.userMessageId ?? "user_" + ++this.nextId;
        this.message(session, child, {
          messageId: child.userMessageId,
          content: update.content,
          senderSessionId: child.parent,
          recipientSessionId: session
        }, true);
        return true;
      }
      child.userMessageId = undefined;
    }
    const scoped = (id) => child ? "acp_child_tool_" + JSON.stringify([session, id]) : id;
    const meta = update._meta?.claudeCode;
    const parentTool = str(meta?.parentToolUseId ?? update.parentToolUseId);
    const parent = parentTool ? scoped(parentTool) : child?.id;
    if (kind === "tool_call" || kind === "tool_call_update") {
      const id = scoped(str(update.toolCallId ?? update.id) || "tool:" + ++this.nextId);
      const owner = this.parents.get(id) ?? parent;
      if (owner && !this.parents.has(id)) {
        for (let p = owner;p; p = this.agents.get(p)?.parent) {
          if (p === id)
            return true;
        }
        this.parents.set(id, owner);
        const agent = this.ensure(owner);
        agent.stream = undefined;
        if (child && owner !== child.id)
          agent.parent ??= child.id;
      }
      tool({ ...update, toolCallId: id }, kind === "tool_call", session);
      return true;
    }
    if (!parent)
      return false;
    if (kind === "agent_message_chunk" || kind === "agent_thought_chunk" || kind === "user_message_chunk") {
      if (child && parent !== child.id)
        this.ensure(parent).parent ??= child.id;
      this.dialogue(parent, kind, update);
    }
    return true;
  }
  delegation(call, status, output) {
    const { id, rawInput: input } = call;
    if (!this.agents.has(id) && ![call.kind, call.name].some((s) => /^(agent|task)$/i.test(s ?? "")))
      return false;
    const parent = this.parents.get(id);
    const agent = this.ensure(id);
    if (parent && parent !== agent.parent) {
      if (agent.parent)
        this.ensure(agent.parent).children.delete(id);
      if (this.tasks.has(id) && !this.hiddenReplay())
        this.emit.itemRemoved(id);
      agent.parent = parent;
    }
    this.status(agent, status);
    agent.item = {
      ...agent.item,
      description: str(input.description) ?? call.title ?? agent.item.description,
      prompt: agent.prompt ?? str(input.prompt),
      agentType: str(input.subagent_type),
      model: str(input.model),
      background: input.run_in_background === true,
      result: status === "running" ? undefined : output ?? agent.item.result
    };
    this.publish(id);
    return true;
  }
  standaloneTerminal(sessionId, id, item) {
    const child = this.sessions.get(sessionId);
    if (!child)
      return false;
    if (child.closed)
      return true;
    const agent = this.ensure(child.id);
    if (item) {
      if (!agent.children.has(id))
        agent.stream = undefined;
      agent.children.set(id, item);
    } else if (!agent.children.delete(id)) {
      return true;
    }
    this.publish(child.id);
    return true;
  }
  attach(toolId, id, item) {
    const parent = this.parents.get(toolId);
    if (!parent)
      return false;
    const agent = this.ensure(parent);
    const first = !agent.children.has(id);
    agent.children.set(id, item);
    if (item.t === "tool" || item.t === "terminal") {
      if (first)
        agent.item.toolUses = (agent.item.toolUses ?? 0) + 1;
      agent.item.activity = item.t === "tool" ? item.target : item.command;
      agent.item.lastTool = item.t === "tool" ? item.tool ?? item.target : item.command;
    }
    this.publish(parent);
    return true;
  }
}

// acp/src/terminal.ts
import { existsSync } from "fs";
import { isAbsolute as isAbsolute2 } from "path";
import process from "process";
class PlainOutput {
  state = "text";
  escaped = false;
  decoder = new TextDecoder;
  decode(chunk) {
    const text = this.decoder.decode(chunk, { stream: chunk !== undefined });
    if (this.state === "text" && !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/.test(text))
      return text;
    let out = "";
    for (const c of text) {
      if (this.state === "string") {
        if (c === "\x07" || c === "\x9C" || this.escaped && c === "\\") {
          this.state = "text";
          this.escaped = false;
        } else
          this.escaped = c === "\x1B";
      } else if (this.state === "escape") {
        this.state = c === "[" ? "csi" : "]PX^_".includes(c) ? "string" : "text";
      } else if (this.state === "csi") {
        if (c >= "@" && c <= "~")
          this.state = "text";
      } else if (c === "\x1B")
        this.state = "escape";
      else if (c === "\x9B")
        this.state = "csi";
      else if ("\x90\x98\x9D\x9E\x9F".includes(c))
        this.state = "string";
      else if (c >= " " && (c < "\x7F" || c > "\x9F") || `\r
	`.includes(c))
        out += c;
    }
    return out;
  }
}
function validString(value) {
  return typeof value === "string" && !value.includes("\x00");
}

class ManagedTerminal {
  id;
  sessionId;
  turnId;
  changed;
  startedAt = Date.now();
  command;
  done;
  exitStatus = null;
  truncated = false;
  toolIds = new Set;
  proc;
  outputLimit;
  chunks = [];
  cachedOutput;
  bytes = 0;
  notification;
  stopping;
  constructor(id, sessionId, turnId, params, resolveCwd, baseEnv, strict, changed) {
    this.id = id;
    this.sessionId = sessionId;
    this.turnId = turnId;
    this.changed = changed;
    const command = params.command;
    const args = params.args ?? [];
    const cwd = params.cwd;
    const limit = params.outputByteLimit ?? (strict ? 1048576 : 262144);
    if (!validString(command) || !command || !Array.isArray(args) || !args.every(validString)) {
      throw new AcpError(ACP_INVALID_PARAMS, "Invalid terminal command or arguments");
    }
    if (cwd != null && (!validString(cwd) || !cwd || strict && !isAbsolute2(cwd))) {
      throw new AcpError(ACP_INVALID_PARAMS, "Invalid terminal cwd");
    }
    if (typeof limit !== "number" || !Number.isInteger(limit) || limit < 0 || limit > 8388608) {
      throw new AcpError(ACP_INVALID_PARAMS, "Invalid terminal outputByteLimit");
    }
    this.outputLimit = limit;
    this.command = command;
    const env = { ...baseEnv };
    const entries = params.env ?? [];
    if (!Array.isArray(entries) && (strict || typeof entries !== "object")) {
      throw new AcpError(ACP_INVALID_PARAMS, "Invalid terminal env");
    }
    for (const entry of Array.isArray(entries) ? entries : Object.entries(entries).map(([name, value]) => ({ name, value }))) {
      const { name, value } = entry ?? {};
      if (!validString(name) || !name || name.includes("=") || !validString(value)) {
        throw new AcpError(ACP_INVALID_PARAMS, "Invalid terminal environment variable");
      }
      env[name] = value;
    }
    let argv = [command, ...args];
    if (!strict && params.args === undefined && /[\s|&;<>()$`"']/.test(command) && !existsSync(command)) {
      argv = process.platform === "win32" ? ["cmd.exe", "/c", command] : ["/bin/sh", "-c", command];
    }
    const proc = Bun.spawn(argv, {
      cwd: resolveCwd(cwd ?? undefined),
      env,
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
      windowsHide: true,
      detached: process.platform !== "win32"
    });
    this.proc = proc;
    const streams = [this.pump(proc.stdout), this.pump(proc.stderr)];
    this.done = proc.exited.then(async (code) => {
      await Promise.allSettled(streams);
      const signal = proc.signalCode ?? null;
      this.exitStatus = { exitCode: signal ? null : code, signal };
      clearTimeout(this.notification);
      this.changed(this);
      return this.exitStatus;
    });
  }
  async pump(stream) {
    const plain = new PlainOutput;
    const reader = stream.getReader();
    try {
      for (;; ) {
        const { done, value } = await reader.read();
        const text = plain.decode(value);
        if (text)
          this.append(Buffer.from(text));
        if (done)
          break;
      }
    } finally {
      reader.releaseLock();
    }
  }
  append(chunk) {
    this.cachedOutput = undefined;
    this.chunks.push(chunk);
    this.bytes += chunk.length;
    while (this.bytes > this.outputLimit) {
      this.truncated = true;
      const first = this.chunks[0];
      let skip = this.bytes - this.outputLimit;
      while (skip < first.length && (first[skip] & 192) === 128)
        skip++;
      if (skip >= first.length) {
        this.chunks.shift();
        this.bytes -= first.length;
      } else {
        this.chunks[0] = first.subarray(skip);
        this.bytes -= skip;
      }
    }
    this.notification ??= setTimeout(() => {
      this.notification = undefined;
      this.changed(this);
    }, 50);
  }
  get output() {
    return this.cachedOutput ??= Buffer.concat(this.chunks, this.bytes).toString();
  }
  get itemId() {
    return "acp_terminal_item_" + this.id;
  }
  get status() {
    return !this.exitStatus ? "running" : this.exitStatus.exitCode === 0 ? "succeeded" : "failed";
  }
  get task() {
    return {
      id: this.id,
      kind: "command",
      description: this.command,
      background: true,
      stoppable: !this.exitStatus,
      startedAt: this.startedAt,
      toolUseId: this.toolIds.values().next().value ?? this.itemId,
      summary: this.output,
      status: this.status
    };
  }
  stop() {
    return this.stopping ??= this.terminate().catch((error) => {
      this.stopping = undefined;
      throw error;
    });
  }
  signal(signal) {
    if (this.exitStatus)
      return;
    if (process.platform === "win32") {
      this.proc.kill(signal);
      return;
    }
    try {
      process.kill(-this.proc.pid, signal);
    } catch (error) {
      if (error.code !== "ESRCH")
        throw error;
    }
  }
  async terminate() {
    if (this.exitStatus)
      return;
    this.signal("SIGTERM");
    let force;
    let deadline;
    try {
      await Promise.race([
        this.done,
        new Promise((_, reject) => {
          force = setTimeout(() => {
            try {
              this.signal("SIGKILL");
            } catch (error) {
              reject(error);
            }
          }, 2000);
          deadline = setTimeout(() => reject(new Error("Terminal did not exit")), 7000);
        })
      ]);
    } finally {
      clearTimeout(force);
      clearTimeout(deadline);
    }
  }
}

// acp/src/bridge.ts
var DEFAULT_VERSION_TIMEOUT_MS = 3000;
var DEFAULT_INIT_TIMEOUT_MS = 60000;
var DEFAULT_CANCEL_GRACE_MS = 1e4;
var MAX_LCS_CELLS = 250000;
var MAX_SYMLINK_DEPTH = 40;
var ACP_PATH_FORBIDDEN = -32001;
var DISABLED_LOCAL_TOOL_MESSAGE = "Local filesystem/terminal tools are disabled for this remote session; use the remote MCP server tools (Read, Edit, Write, Bash, TaskStop) instead.";
var SLASH_COMMAND_PATTERN = /^\/[A-Za-z0-9][A-Za-z0-9:_-]*(?:\s|$)/;
function formatAcpMcpServers(servers) {
  if (!Array.isArray(servers) || servers.length === 0)
    return [];
  const out = [];
  for (const server of servers) {
    if (!server || typeof server !== "object")
      continue;
    if (typeof server.name !== "string" || server.name.length === 0 || typeof server.url !== "string" || server.url.length === 0) {
      continue;
    }
    const headers = server.headers && typeof server.headers === "object" ? Object.entries(server.headers).filter(([k, v]) => typeof k === "string" && typeof v === "string").map(([name, value]) => ({ name, value })) : [];
    out.push({
      type: server.type ?? "http",
      name: server.name,
      url: server.url,
      headers
    });
  }
  return out;
}
function isMcpUnsupportedError(err) {
  if (!(err instanceof AcpError))
    return false;
  if (err.closed || err.code === -32000 || err.code === ACP_TIMEOUT_CODE) {
    return false;
  }
  if (err.code === ACP_INVALID_PARAMS)
    return true;
  const msg = `${err.message} ${typeof err.data === "string" ? err.data : ""}`.toLowerCase();
  if (!msg.includes("mcp"))
    return false;
  return msg.includes("unsupported") || msg.includes("not supported") || msg.includes("invalid") || msg.includes("unknown") || msg.includes("http") || msg.includes("transport") || msg.includes("not allowed") || msg.includes("disabled");
}
function asRecord2(value) {
  if (value && typeof value === "object" && !Array.isArray(value)) {
    return value;
  }
  return {};
}
function asString(value) {
  return typeof value === "string" && value.length > 0 ? value : undefined;
}
function asNumber(value) {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}
function errnoCode(err) {
  return err && typeof err === "object" && "code" in err ? String(err.code) : undefined;
}
function normalizeAcpPath(raw) {
  if (raw.startsWith("file://")) {
    try {
      return fileURLToPath(raw);
    } catch {
      return raw;
    }
  }
  return raw;
}
function realpathWithMissingTail(target, depth = 0) {
  if (depth > MAX_SYMLINK_DEPTH) {
    throw new AcpError(ACP_PATH_FORBIDDEN, `Too many symbolic links while resolving "${target}"`);
  }
  const abs = resolve(target);
  const missing = [];
  let cursor = abs;
  while (true) {
    let stats;
    try {
      stats = lstatSync2(cursor);
    } catch (err) {
      const code = errnoCode(err);
      if (code === "ENOENT" || code === "ENOTDIR") {
        const parent = dirname2(cursor);
        if (parent === cursor)
          break;
        const segment = basename2(cursor);
        if (segment)
          missing.unshift(segment);
        cursor = parent;
        continue;
      }
      throw new AcpError(ACP_PATH_FORBIDDEN, `Cannot inspect path "${cursor}": ${String(err)}`);
    }
    if (stats.isSymbolicLink()) {
      let linkTarget;
      try {
        linkTarget = readlinkSync(cursor);
      } catch (err) {
        throw new AcpError(ACP_PATH_FORBIDDEN, `Cannot read symbolic link "${cursor}": ${String(err)}`);
      }
      const nextTarget = isAbsolute3(linkTarget) ? linkTarget : resolve(dirname2(cursor), linkTarget);
      const resolvedLink = realpathWithMissingTail(nextTarget, depth + 1);
      return missing.length > 0 ? join2(resolvedLink, ...missing) : resolvedLink;
    }
    try {
      const base = realpathSync2(cursor);
      return missing.length > 0 ? join2(base, ...missing) : base;
    } catch (err) {
      throw new AcpError(ACP_PATH_FORBIDDEN, `Cannot resolve canonical path "${cursor}": ${String(err)}`);
    }
  }
  return missing.length > 0 ? join2(cursor, ...missing) : cursor;
}
function parseAcpFilePath(rawPath) {
  if (rawPath.startsWith("file://")) {
    try {
      return fileURLToPath(rawPath);
    } catch {
      throw new AcpError(ACP_PATH_FORBIDDEN, `Invalid file URL: "${rawPath}"`);
    }
  }
  return rawPath;
}
function isFilesystemRoot(filePath) {
  return dirname2(filePath) === filePath;
}
function isWithinCanonicalDir(rootReal, candidateReal) {
  const rel = relative(rootReal, candidateReal);
  return rel === "" || !rel.startsWith(`..${sep}`) && rel !== ".." && !isAbsolute3(rel);
}
function resolveWorkspacePath(workspaceRoot, rawPath, folders) {
  const normalized = parseAcpFilePath(rawPath);
  const rootReal = realpathWithMissingTail(workspaceRoot);
  const candidate = isAbsolute3(normalized) ? normalized : resolve(workspaceRoot, normalized);
  const candidateReal = realpathWithMissingTail(candidate);
  if (!isWithinCanonicalDir(rootReal, candidateReal) && !folders.some((folder) => isWithinCanonicalDir(folder, candidateReal))) {
    throw new AcpError(ACP_PATH_FORBIDDEN, `Path "${rawPath}" escapes workspace "${workspaceRoot}"`);
  }
  return candidateReal;
}
function resolveReadablePath(workspaceRoot, rawPath, brief, handoffDir, folders = []) {
  const normalized = parseAcpFilePath(rawPath);
  const candidate = isAbsolute3(normalized) ? normalized : resolve(workspaceRoot, normalized);
  const candidateReal = realpathWithMissingTail(candidate);
  const rootReal = realpathWithMissingTail(workspaceRoot);
  if (isWithinCanonicalDir(rootReal, candidateReal) || folders.some((folder) => isWithinCanonicalDir(folder, candidateReal))) {
    return candidateReal;
  }
  const allowedDirs = [];
  const allowedFiles = new Set;
  const tryCanonical = (value) => {
    if (typeof value !== "string")
      return null;
    const trimmed = value.trim();
    if (!trimmed)
      return null;
    try {
      const parsed = parseAcpFilePath(trimmed);
      const abs = isAbsolute3(parsed) ? parsed : resolve(workspaceRoot, parsed);
      return realpathWithMissingTail(abs);
    } catch {
      return null;
    }
  };
  const addDir = (value) => {
    const canonical = tryCanonical(value);
    if (canonical && !isFilesystemRoot(canonical)) {
      allowedDirs.push(canonical);
    }
  };
  const addFile = (value) => {
    const canonical = tryCanonical(value);
    if (canonical)
      allowedFiles.add(canonical);
  };
  if (brief && typeof brief === "object") {
    if (brief.ownPrompt !== true) {
      if (Array.isArray(brief.files)) {
        for (const file of brief.files) {
          if (file && typeof file === "object")
            addFile(file.path);
        }
      }
      if (Array.isArray(brief.skills)) {
        for (const skill of brief.skills) {
          if (!skill || typeof skill !== "object")
            continue;
          if (typeof skill.path !== "string" || !skill.path.trim())
            continue;
          const canonicalSkill = tryCanonical(skill.path);
          if (canonicalSkill) {
            allowedFiles.add(canonicalSkill);
            const canonicalParent = dirname2(canonicalSkill);
            if (!isFilesystemRoot(canonicalParent)) {
              allowedDirs.push(canonicalParent);
            }
          }
          try {
            const parsed = parseAcpFilePath(skill.path.trim());
            const abs = isAbsolute3(parsed) ? parsed : resolve(workspaceRoot, parsed);
            const rawParent = dirname2(abs);
            if (!isFilesystemRoot(rawParent)) {
              const parentReal = realpathWithMissingTail(rawParent);
              if (!isFilesystemRoot(parentReal)) {
                allowedDirs.push(parentReal);
              }
            }
          } catch {}
        }
      }
      if (Array.isArray(brief.commands)) {
        for (const cmd of brief.commands) {
          if (!cmd || typeof cmd !== "object")
            continue;
          if (typeof cmd.path !== "string" || !cmd.path.trim())
            continue;
          const canonicalCmd = tryCanonical(cmd.path);
          if (canonicalCmd) {
            allowedFiles.add(canonicalCmd);
            if (cmd.isSkill !== false) {
              const canonicalParent = dirname2(canonicalCmd);
              if (!isFilesystemRoot(canonicalParent)) {
                allowedDirs.push(canonicalParent);
              }
            }
          }
          if (cmd.isSkill !== false) {
            try {
              const parsed = parseAcpFilePath(cmd.path.trim());
              const abs = isAbsolute3(parsed) ? parsed : resolve(workspaceRoot, parsed);
              const rawParent = dirname2(abs);
              if (!isFilesystemRoot(rawParent)) {
                const parentReal = realpathWithMissingTail(rawParent);
                if (!isFilesystemRoot(parentReal)) {
                  allowedDirs.push(parentReal);
                }
              }
            } catch {}
          }
        }
      }
      addDir(brief.skillsDirectory);
      addDir(brief.autoMemoryDir);
    }
    if (Array.isArray(brief.readable)) {
      for (const entry of brief.readable)
        addDir(entry);
    }
    if (Array.isArray(brief.directories)) {
      for (const entry of brief.directories)
        addDir(entry);
    }
  }
  addDir(handoffDir);
  if (allowedFiles.has(candidateReal)) {
    return candidateReal;
  }
  for (const dirReal of allowedDirs) {
    if (isWithinCanonicalDir(dirReal, candidateReal)) {
      return candidateReal;
    }
  }
  throw new AcpError(ACP_PATH_FORBIDDEN, `Path "${rawPath}" escapes workspace "${workspaceRoot}"`);
}
function extractContentText(content) {
  if (typeof content === "string")
    return content;
  if (Array.isArray(content)) {
    return content.map((item) => extractContentText(item)).filter((s) => s.length > 0).join("");
  }
  if (content && typeof content === "object") {
    const rec = content;
    if (typeof rec.text === "string")
      return rec.text;
    if (rec.content !== undefined)
      return extractContentText(rec.content);
  }
  return "";
}
function computeLineDiff(oldText, newText) {
  const oldLines = oldText == null || oldText.length === 0 ? [] : oldText.split(`
`);
  const newLines = newText.length === 0 ? [] : newText.split(`
`);
  if (oldLines.length === 0) {
    const lines2 = newLines.map((text, idx) => ({
      type: "added",
      lineNumber: idx + 1,
      text
    }));
    return { lines: lines2, added: lines2.length, removed: 0 };
  }
  if (newLines.length === 0) {
    const lines2 = oldLines.map((text, idx) => ({
      type: "removed",
      lineNumber: idx + 1,
      text
    }));
    return { lines: lines2, added: 0, removed: lines2.length };
  }
  let prefix = 0;
  while (prefix < oldLines.length && prefix < newLines.length && oldLines[prefix] === newLines[prefix]) {
    prefix++;
  }
  let suffix = 0;
  while (suffix < oldLines.length - prefix && suffix < newLines.length - prefix && oldLines[oldLines.length - 1 - suffix] === newLines[newLines.length - 1 - suffix]) {
    suffix++;
  }
  const lines = [];
  let added = 0;
  let removed = 0;
  const contextStart = Math.max(0, prefix - 3);
  for (let i = contextStart;i < prefix; i++) {
    lines.push({ type: "context", lineNumber: i + 1, text: newLines[i] });
  }
  const oldMid = oldLines.slice(prefix, oldLines.length - suffix);
  const newMid = newLines.slice(prefix, newLines.length - suffix);
  const n = oldMid.length;
  const m = newMid.length;
  if (n * m > MAX_LCS_CELLS) {
    for (let i = 0;i < n; i++) {
      lines.push({
        type: "removed",
        lineNumber: prefix + i + 1,
        text: oldMid[i]
      });
      removed++;
    }
    for (let j = 0;j < m; j++) {
      lines.push({
        type: "added",
        lineNumber: prefix + j + 1,
        text: newMid[j]
      });
      added++;
    }
  } else {
    const dp = new Uint32Array((n + 1) * (m + 1));
    const width = m + 1;
    for (let i2 = n - 1;i2 >= 0; i2--) {
      for (let j2 = m - 1;j2 >= 0; j2--) {
        if (oldMid[i2] === newMid[j2]) {
          dp[i2 * width + j2] = dp[(i2 + 1) * width + (j2 + 1)] + 1;
        } else {
          const down = dp[(i2 + 1) * width + j2];
          const right = dp[i2 * width + (j2 + 1)];
          dp[i2 * width + j2] = down >= right ? down : right;
        }
      }
    }
    let i = 0;
    let j = 0;
    while (i < n || j < m) {
      if (i < n && j < m && oldMid[i] === newMid[j]) {
        lines.push({
          type: "context",
          lineNumber: prefix + j + 1,
          text: newMid[j]
        });
        i++;
        j++;
      } else if (j < m && (i === n || dp[i * width + (j + 1)] >= dp[(i + 1) * width + j])) {
        lines.push({
          type: "added",
          lineNumber: prefix + j + 1,
          text: newMid[j]
        });
        added++;
        j++;
      } else {
        lines.push({
          type: "removed",
          lineNumber: prefix + i + 1,
          text: oldMid[i]
        });
        removed++;
        i++;
      }
    }
  }
  const suffixCount = Math.min(3, suffix);
  for (let k = 0;k < suffixCount; k++) {
    const newIdx = newLines.length - suffix + k;
    lines.push({
      type: "context",
      lineNumber: newIdx + 1,
      text: newLines[newIdx]
    });
  }
  return { lines, added, removed };
}
function mapToolKind(kind) {
  switch (kind) {
    case "read":
      return "read";
    case "edit":
    case "delete":
    case "move":
      return "edit";
    case "search":
      return "search";
    case "execute":
      return "command";
    case "fetch":
      return "web";
    case "think":
    case "other":
    default:
      return "other";
  }
}
function mapToolStatus(status) {
  switch (status) {
    case "completed":
      return "succeeded";
    case "failed":
      return "failed";
    case "cancelled":
    case "canceled":
    case "denied":
      return "denied";
    case "pending":
    case "in_progress":
    default:
      return "running";
  }
}
function mapCommandStatus(status) {
  switch (status) {
    case "completed":
      return "succeeded";
    case "failed":
    case "cancelled":
    case "canceled":
    case "denied":
      return "failed";
    case "pending":
    case "in_progress":
    default:
      return "running";
  }
}
function parseTimestampMs(raw) {
  if (typeof raw === "number" && Number.isFinite(raw)) {
    return raw < 1000000000000 ? Math.round(raw * 1000) : Math.round(raw);
  }
  if (typeof raw === "string") {
    const parsed = Date.parse(raw);
    if (!Number.isNaN(parsed))
      return parsed;
  }
  return Date.now();
}
function parseUsdCost(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw))
    return;
  const rec = raw;
  const amount = asNumber(rec.amount);
  if (amount === undefined)
    return;
  const currency = asString(rec.currency)?.trim();
  if (currency && currency.toUpperCase() !== "USD")
    return;
  return amount;
}
function normalizeUsageModel(raw) {
  const model = asString(raw)?.trim();
  if (!model || model === "<synthetic>" || model === "default") {
    return;
  }
  return model;
}
function hasTokenFields(usage) {
  if (!usage)
    return false;
  return usage.inputTokens !== undefined || usage.outputTokens !== undefined || usage.cacheReadTokens !== undefined || usage.cacheCreationTokens !== undefined || usage.reasoningTokens !== undefined || usage.totalTokens !== undefined;
}
function accumulateUsage(acc, next) {
  const out = acc ? { ...acc } : {};
  const keys = [
    "inputTokens",
    "outputTokens",
    "cacheReadTokens",
    "cacheCreationTokens",
    "reasoningTokens",
    "totalTokens"
  ];
  for (const key of keys) {
    const val = next[key];
    if (val !== undefined)
      out[key] = (out[key] ?? 0) + val;
  }
  if (next.tokensPerSecond !== undefined) {
    out.tokensPerSecond = next.tokensPerSecond;
  }
  if (next.model !== undefined) {
    out.model = next.model;
  }
  return out;
}
function parseUsage(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw))
    return;
  const u = raw;
  const inputTokens = asNumber(u.inputTokens ?? u.input_tokens);
  const outputTokens = asNumber(u.outputTokens ?? u.output_tokens);
  const cacheReadTokens = asNumber(u.cachedReadTokens ?? u.cacheReadTokens ?? u.cache_read_tokens ?? u.cache_read_input_tokens);
  const cacheCreationTokens = asNumber(u.cachedWriteTokens ?? u.cacheCreationTokens ?? u.cacheWriteTokens ?? u.cache_creation_tokens ?? u.cache_creation_input_tokens);
  const reasoningTokens = asNumber(u.thoughtTokens ?? u.reasoningTokens ?? u.thought_tokens ?? u.reasoning_tokens);
  const totalTokens = asNumber(u.totalTokens ?? u.total_tokens);
  const tokensPerSecond = asNumber(u.tokensPerSecond ?? u.tokens_per_second);
  const costUsd = asNumber(u.costUsd ?? u.cost_usd ?? u.totalCostUsd) ?? parseUsdCost(u.cost);
  const model = normalizeUsageModel(u.model);
  if (inputTokens === undefined && outputTokens === undefined && cacheReadTokens === undefined && cacheCreationTokens === undefined && reasoningTokens === undefined && totalTokens === undefined && tokensPerSecond === undefined && costUsd === undefined && model === undefined) {
    return;
  }
  return {
    ...inputTokens !== undefined ? { inputTokens } : {},
    ...outputTokens !== undefined ? { outputTokens } : {},
    ...cacheReadTokens !== undefined ? { cacheReadTokens } : {},
    ...cacheCreationTokens !== undefined ? { cacheCreationTokens } : {},
    ...reasoningTokens !== undefined ? { reasoningTokens } : {},
    ...totalTokens !== undefined ? { totalTokens } : {},
    ...tokensPerSecond !== undefined ? { tokensPerSecond } : {},
    ...costUsd !== undefined ? { costUsd } : {},
    ...model !== undefined ? { model } : {}
  };
}
function parseOptionsList(raw) {
  if (!Array.isArray(raw))
    return [];
  const out = [];
  for (const entry of raw) {
    if (!entry || typeof entry !== "object")
      continue;
    const rec = entry;
    const id = asString(rec.value ?? rec.id ?? rec.modelId ?? rec.modeId);
    if (!id)
      continue;
    const label = asString(rec.name ?? rec.label) ?? id;
    const description = asString(rec.description);
    const brand = asString(rec.brand);
    const option = {
      id,
      label,
      ...description ? { description } : {},
      ...brand ? { brand } : {},
      ...rec.caution === true ? { caution: true } : {}
    };
    if (rec.group && typeof rec.group === "object") {
      const g = rec.group;
      const gid = asString(g.id) ?? asString(g.name);
      const glabel = asString(g.label) ?? asString(g.name);
      if (gid && glabel) {
        option.group = {
          id: gid,
          label: glabel,
          ...asString(g.warning) ? { warning: asString(g.warning) } : {},
          ...asString(g.brand) ? { brand: asString(g.brand) } : {}
        };
      }
    }
    out.push(option);
  }
  return out;
}
function parseConfigOptions(raw, configOptionIds, customParser, complete = false) {
  const patch = {};
  if (Array.isArray(raw)) {
    if (complete) {
      for (const kind of ["model", "mode", "effort"]) {
        if (configOptionIds.delete(kind)) {
          patch[kind] = { options: [], selected: null };
        }
      }
    }
    for (const item of raw) {
      if (!item || typeof item !== "object")
        continue;
      const opt = item;
      if (complete && opt.type !== undefined && opt.type !== "select")
        continue;
      const optId = asString(opt.id);
      if (!optId)
        continue;
      const category = (asString(opt.category) ?? "").toLowerCase();
      const lowerId = optId.toLowerCase();
      const selected = asString(opt.currentValue ?? opt.value) ?? null;
      const rawChoices = Array.isArray(opt.options) ? opt.options.flatMap((entry) => {
        if (entry && typeof entry === "object" && Array.isArray(entry.options)) {
          const groupRec = entry;
          const group = {
            id: asString(groupRec.group) ?? asString(groupRec.id) ?? "group",
            label: asString(groupRec.name) ?? asString(groupRec.label) ?? "Group"
          };
          return groupRec.options.map((sub) => sub && typeof sub === "object" ? { ...sub, group } : sub);
        }
        return [entry];
      }) : [];
      const options = parseOptionsList(rawChoices);
      const choice = {
        ...options.length > 0 || complete && Array.isArray(opt.options) ? { options } : {},
        selected
      };
      const inferId = !complete || !category;
      if (category === "model" || inferId && (lowerId === "model" || lowerId.endsWith("_model"))) {
        configOptionIds.set("model", optId);
        patch.model = choice;
      } else if (category === "mode" || inferId && lowerId === "mode") {
        configOptionIds.set("mode", optId);
        patch.mode = choice;
      } else if (category === "thought_level" || category === "reasoning_effort" || category === "effort" || inferId && (lowerId.includes("thought") || lowerId.includes("effort") || lowerId.includes("reasoning"))) {
        configOptionIds.set("effort", optId);
        patch.effort = choice;
      }
    }
  }
  if (customParser) {
    Object.assign(patch, customParser(raw));
  }
  return patch;
}
function parseSessionMetadata(res, configOptionIds, customParser, complete = false) {
  const patch = {};
  if (Array.isArray(res.modes)) {
    patch.mode = {
      options: parseOptionsList(res.modes),
      selected: asString(res.currentModeId) ?? null
    };
  } else if (res.modes && typeof res.modes === "object") {
    const modes = asRecord2(res.modes);
    const options = parseOptionsList(modes.availableModes ?? modes.options);
    const selected = asString(modes.currentModeId ?? modes.selected);
    patch.mode = {
      ...options.length > 0 ? { options } : {},
      ...selected !== undefined ? { selected } : {}
    };
  }
  if (res.models && typeof res.models === "object") {
    const models = asRecord2(res.models);
    const options = parseOptionsList(models.availableModels ?? models.options);
    const selected = asString(models.currentModelId ?? models.selected);
    patch.model = {
      ...options.length > 0 ? { options } : {},
      ...selected !== undefined ? { selected } : {}
    };
  }
  if (res.configOptions !== undefined) {
    Object.assign(patch, parseConfigOptions(res.configOptions, configOptionIds, customParser, complete));
  }
  return patch;
}
async function probeVersion(executable, versionArgs, env) {
  const clean = {};
  for (const [k, v] of Object.entries(env)) {
    if (v !== undefined)
      clean[k] = v;
  }
  try {
    const spawnSpec = resolveSpawnCommand2(executable, versionArgs, { env });
    const proc = Bun.spawn([spawnSpec.command, ...spawnSpec.args], {
      stdout: "pipe",
      stderr: "pipe",
      stdin: "ignore",
      env: clean,
      windowsHide: true
    });
    const timer = setTimeout(() => {
      try {
        proc.kill("SIGKILL");
      } catch {}
    }, DEFAULT_VERSION_TIMEOUT_MS);
    const [stdout, stderr, exitCode] = await Promise.all([
      new Response(proc.stdout).text().catch(() => ""),
      new Response(proc.stderr).text().catch(() => ""),
      proc.exited.catch(() => null)
    ]);
    clearTimeout(timer);
    if (exitCode !== 0) {
      return { exitCode };
    }
    const combined = `${stdout}
${stderr}`;
    const firstLine = combined.split(/\r?\n/).map((l) => l.trim()).find((l) => l.length > 0);
    return { version: firstLine, exitCode };
  } catch {
    return { exitCode: null };
  }
}
function buildDiffFromBlock(block, fallbackPath) {
  const path = normalizeAcpPath(asString(block.path) ?? fallbackPath);
  if (typeof block.diff === "string") {
    const parsed2 = parseUnifiedDiff(block.diff);
    return {
      path,
      ...parsed2,
      isNew: block.oldText === null,
      unifiedDiff: block.diff
    };
  }
  const oldText = typeof block.oldText === "string" ? block.oldText : block.oldText === null ? null : undefined;
  const newText = typeof block.newText === "string" ? block.newText : "";
  const parsed = computeLineDiff(oldText, newText);
  return {
    path,
    ...parsed,
    isNew: oldText === null || oldText === undefined,
    oldText: oldText ?? null
  };
}
function selectPermissionOption(options, decision) {
  const byKind = (kind) => options.find((o) => o.kind === kind);
  if (decision === "allowAlways") {
    const pick = byKind("allow_always") ?? byKind("allow_once") ?? options[0];
    return pick ? { outcome: "selected", optionId: pick.optionId } : { outcome: "cancelled" };
  }
  if (decision === "allowOnce") {
    const pick = byKind("allow_once") ?? byKind("allow_always") ?? options[0];
    return pick ? { outcome: "selected", optionId: pick.optionId } : { outcome: "cancelled" };
  }
  const denyPick = byKind("reject_once") ?? byKind("reject_always");
  return denyPick ? { outcome: "selected", optionId: denyPick.optionId } : { outcome: "cancelled" };
}
function buildMergedEnv(host, opts, extra) {
  return {
    ...host.env,
    ...opts.env ? opts.env(host) : undefined,
    ...extra
  };
}
var textEncoder = new TextEncoder;
function toolCallOutput(call) {
  const parts = [];
  for (const block of call.content) {
    if (!block || typeof block !== "object")
      continue;
    const rec = block;
    if (rec.type === "content") {
      const text = extractContentText(rec.content);
      if (text)
        parts.push(text);
    } else if (rec.type === "terminal") {
      const termId = asString(rec.terminalId ?? rec.id);
      const term = termId ? call.terminals?.get(termId) : undefined;
      if (term?.output)
        parts.push(term.output);
      else if (!term && typeof rec.output === "string")
        parts.push(rec.output);
    } else if (typeof rec.text === "string" && rec.type !== "diff") {
      parts.push(rec.text);
    }
  }
  if (parts.length > 0)
    return parts.join(`
`);
  const raw = call.rawOutput;
  if (typeof raw === "string" && raw.length > 0)
    return raw;
  if (raw && typeof raw === "object" && !Array.isArray(raw)) {
    const rec = raw;
    for (const key of ["output", "result", "text", "message", "stdout"]) {
      if (typeof rec[key] === "string" && rec[key].length > 0) {
        return rec[key];
      }
    }
    const meaningful = Object.entries(rec).some(([k, v]) => k !== "exit_code" && k !== "exitCode" && v != null && String(v) !== "");
    if (meaningful)
      return JSON.stringify(rec, null, 2);
  } else if (Array.isArray(raw) && raw.length > 0) {
    return JSON.stringify(raw, null, 2);
  }
  return;
}
function collectImageBlocks(value, out) {
  if (!value)
    return;
  if (Array.isArray(value)) {
    for (const entry of value)
      collectImageBlocks(entry, out);
    return;
  }
  if (typeof value !== "object")
    return;
  const rec = value;
  if (rec.type === "content" && rec.content !== undefined) {
    collectImageBlocks(rec.content, out);
    return;
  }
  if (rec.type !== "image")
    return;
  const name = asString(rec.name);
  const flatData = asString(rec.data);
  if (flatData) {
    const mediaType = asString(rec.mediaType ?? rec.mimeType ?? rec.media_type) ?? "image/png";
    out.push({ data: flatData, mediaType, ...name ? { name } : {} });
    return;
  }
  if (rec.source && typeof rec.source === "object" && !Array.isArray(rec.source)) {
    const src = rec.source;
    const srcType = asString(src.type);
    if (srcType && srcType !== "base64")
      return;
    const srcData = asString(src.data);
    if (!srcData)
      return;
    const mediaType = asString(src.media_type ?? src.mediaType ?? src.mimeType ?? rec.mediaType ?? rec.mimeType) ?? "image/png";
    out.push({ data: srcData, mediaType, ...name ? { name } : {} });
  }
}
function toolCallImages(call) {
  const images = [];
  collectImageBlocks(call.content, images);
  if (images.length === 0 && call.rawOutput !== undefined) {
    if (Array.isArray(call.rawOutput)) {
      collectImageBlocks(call.rawOutput, images);
    } else if (call.rawOutput && typeof call.rawOutput === "object") {
      const rec = call.rawOutput;
      if (rec.content !== undefined) {
        collectImageBlocks(rec.content, images);
      } else if (rec.type === "image") {
        collectImageBlocks(rec, images);
      }
    }
  }
  return images;
}
function createAcpKernel(opts) {
  const binaryConfigKey = opts.binaryConfigKey ?? "binaryPath";
  const argsConfigKey = opts.argsConfigKey ?? "extraArgs";
  const mcpUnsupportedClients = new WeakSet;
  async function resolveLaunch(host, cwd, settings, purpose, instanceId) {
    if (opts.resolveLaunch) {
      return await opts.resolveLaunch(host, cwd, settings, purpose, instanceId);
    }
    const env = buildMergedEnv(host, opts);
    const configuredPath = asString(host.config[binaryConfigKey]);
    const extraArgs = parseCliArgs(host.config[argsConfigKey]);
    const executable = findExecutable(opts.binary, {
      configuredPath,
      alternates: opts.alternateBinaries,
      env
    });
    if (!executable) {
      const hint = opts.installCommand ? ` Install with: ${opts.installCommand}` : "";
      throw new Error(`${opts.binary} not found.${hint}`);
    }
    return {
      command: executable,
      args: [...opts.args ?? [], ...extraArgs],
      env,
      cwd
    };
  }
  async function checkHealth(host) {
    let executable = null;
    let env = buildMergedEnv(host, opts);
    if (opts.resolveLaunch) {
      let spec;
      try {
        spec = await opts.resolveLaunch(host, process2.cwd(), {}, "health");
      } catch (err) {
        return {
          status: "failed",
          message: err instanceof Error ? err.message : String(err),
          installCommand: opts.installCommand,
          loginHint: opts.loginHint
        };
      }
      if (!spec.command || spec.command.trim().length === 0) {
        return {
          status: "failed",
          message: "No ACP command configured",
          installCommand: opts.installCommand,
          loginHint: opts.loginHint
        };
      }
      env = buildMergedEnv(host, opts, spec.env);
      executable = findExecutable(spec.command, {
        configuredPath: spec.command,
        env
      });
      if (!executable) {
        return {
          status: "failed",
          message: `${spec.command} not found`,
          installCommand: opts.installCommand,
          loginHint: opts.loginHint
        };
      }
    } else {
      const configuredPath = asString(host.config[binaryConfigKey]);
      executable = findExecutable(opts.binary, {
        configuredPath,
        alternates: opts.alternateBinaries,
        env
      });
      if (!executable) {
        return {
          status: "failed",
          message: `${opts.binary} not found`,
          installCommand: opts.installCommand,
          loginHint: opts.loginHint
        };
      }
    }
    const versionProbe = await probeVersion(executable, opts.versionArgs ?? ["--version"], env);
    if (opts.checkAuth) {
      const authResult = await opts.checkAuth(host, executable);
      if (authResult) {
        return {
          ...authResult,
          ...versionProbe.version && !authResult.version ? { version: versionProbe.version } : {}
        };
      }
    }
    return {
      status: "ready",
      ...versionProbe.version ? { version: versionProbe.version } : {}
    };
  }
  async function queryAcpSessions(host, cwd) {
    let spec;
    try {
      spec = await resolveLaunch(host, cwd ?? process2.cwd(), {}, "catalog");
    } catch {
      return [];
    }
    const client = new AcpClient({
      command: spec.command,
      args: spec.args,
      cwd: spec.cwd ?? cwd,
      env: buildMergedEnv(host, opts, spec.env),
      defaultTimeoutMs: 1e4
    });
    try {
      const initRes = await client.request("initialize", {
        protocolVersion: 1,
        clientCapabilities: { fs: {}, terminal: false },
        clientInfo: opts.initClientInfo ?? {
          name: "baocode",
          version: host.appVersion || "0.1.0"
        }
      });
      const caps = asRecord2(initRes.agentCapabilities);
      const sessionCaps = asRecord2(caps.sessionCapabilities);
      if (caps.sessionCapabilities !== undefined && sessionCaps.list === undefined && caps.listSessions !== true) {
        return [];
      }
      const records = [];
      const seenCursors = new Set;
      const deadline = Date.now() + 1e4;
      let cursor;
      do {
        const remaining = deadline - Date.now();
        if (remaining <= 0)
          break;
        const page = await client.request("session/list", {
          ...cwd ? { cwd } : {},
          ...cursor ? { cursor } : {}
        }, { timeoutMs: remaining }).catch(() => null);
        if (!Array.isArray(page?.sessions))
          break;
        for (const item of page.sessions) {
          const rec = asRecord2(item);
          const id = asString(rec.sessionId ?? rec.id);
          if (!id)
            continue;
          const path = normalizeAcpPath(asString(rec.cwd) ?? cwd ?? "");
          if (opts.id === "generic-acp" && (!isAbsolute3(path) || cwd && relative(cwd, path) !== ""))
            continue;
          records.push({
            id,
            title: asString(rec.title ?? rec.name) ?? "",
            updatedAt: parseTimestampMs(rec.updatedAt ?? rec.updated_at),
            cwd: path,
            ...asString(rec.path) ? { path: asString(rec.path) } : {}
          });
        }
        cursor = asString(page.nextCursor);
        if (!cursor || seenCursors.has(cursor))
          break;
        seenCursors.add(cursor);
      } while (opts.id === "generic-acp");
      records.sort((a, b) => b.updatedAt - a.updatedAt);
      return records;
    } catch (err) {
      if (err instanceof AcpError && err.code === ACP_METHOD_NOT_FOUND) {
        return [];
      }
      return [];
    } finally {
      await client.close();
    }
  }
  const hasCatalog = Boolean(opts.listSessions) || (opts.capabilities?.includes("catalog") ?? false);
  const catalog = hasCatalog ? {
    async projects(host) {
      if (opts.listSessions) {
        return await opts.listSessions(host);
      }
      const sessions = await queryAcpSessions(host);
      const byCwd = new Map;
      for (const session of sessions) {
        const key = session.cwd || "";
        const list = byCwd.get(key) ?? [];
        list.push(session);
        byCwd.set(key, list);
      }
      const projects = [];
      for (const [path, list] of byCwd) {
        list.sort((a, b) => b.updatedAt - a.updatedAt);
        projects.push({ path, sessions: list });
      }
      projects.sort((a, b) => (b.sessions[0]?.updatedAt ?? 0) - (a.sessions[0]?.updatedAt ?? 0));
      return projects;
    },
    async sessionsIn(cwd, host) {
      if (opts.listSessions) {
        const projects = await opts.listSessions(host, cwd);
        const exact = projects.find((p) => p.path === cwd);
        if (exact)
          return exact.sessions;
        return projects.flatMap((p) => p.sessions.filter((s) => s.cwd === cwd));
      }
      return await queryAcpSessions(host, cwd);
    }
  } : undefined;
  function createSession(ctx) {
    const workspaceRoot = ctx.cwd ? resolve(ctx.cwd) : process2.cwd();
    const genericAcp = opts.id === "generic-acp";
    const workspaceFolders = genericAcp ? (ctx.workspace?.folders ?? []).filter((path) => isAbsolute3(path)).map((path) => realpathWithMissingTail(path)).filter((path) => !isFilesystemRoot(path)) : [];
    const { emit, host } = ctx;
    let client = null;
    let startPromise = null;
    let clientProxyKey = null;
    let pendingProxyRestart = false;
    let resolvedMcp = null;
    let lastMcpServers = null;
    let acpSessionId = ctx.resume?.id ?? null;
    let transientSession = false;
    let disposed = false;
    let intentionalClose = false;
    let activeTurnId = null;
    let cancelled = false;
    let cancelGraceTimer = null;
    let loadingHistory = false;
    const cancelGraceMs = opts.cancelGraceMs ?? DEFAULT_CANCEL_GRACE_MS;
    function clearTurnTimers() {
      if (cancelGraceTimer !== null) {
        clearTimeout(cancelGraceTimer);
        cancelGraceTimer = null;
      }
    }
    let lastSessionCostUsd = null;
    let turnCostDeltaUsd = 0;
    let turnUpdateUsage = null;
    let currentModel = null;
    let serverModel = null;
    let serverMode = null;
    let startGen = 0;
    const seenTurns = new Set;
    const briefInjectedSessions = new Set;
    let brief = ctx.brief;
    let promptCaps = {};
    let agentCommands = [];
    let configChanges = Promise.resolve();
    let modeOptions = [];
    let modelOptions = [];
    let effortOptions = [];
    let serverEffort = null;
    const desiredSettings = {};
    for (const [key, value] of Object.entries(ctx.settings)) {
      if (key === "endFallback" || key === "acpAgentId" || key === "historyAlreadyShown")
        continue;
      if (key === "context") {
        if (!("contextSize" in ctx.settings)) {
          desiredSettings.contextSize = value;
        }
        continue;
      }
      desiredSettings[key] = value;
    }
    const configOptionIds = new Map;
    const toolCalls = new Map;
    const emittedDiffs = new Set;
    const terminals = new Map;
    const managedTasks = genericAcp && opts.capabilities?.includes("backgroundTasks");
    let releasePending = false;
    const pendingApprovals = new Map;
    let itemSeq = 0;
    let permSeq = 0;
    let activeAssistantId = null;
    let assistantText = "";
    let activeThoughtId = null;
    let thoughtText = "";
    let thoughtStartedAt = 0;
    let activeReplayUserId = null;
    let replayUserText = "";
    let activitySet = false;
    let currentEnv = buildMergedEnv(host, opts);
    const initialPatch = {
      health: { status: "idle" }
    };
    if (acpSessionId)
      initialPatch.sessionId = acpSessionId;
    if (opts.defaultModels?.length) {
      initialPatch.model = {
        options: opts.defaultModels,
        selected: desiredSettings.model ?? opts.defaultModels[0].id
      };
      currentModel = initialPatch.model.selected ?? null;
    }
    if (opts.defaultModes?.length) {
      initialPatch.mode = {
        options: opts.defaultModes,
        selected: desiredSettings.mode ?? opts.defaultModes[0].id
      };
    }
    if (opts.defaultCommands?.length) {
      initialPatch.commands = opts.defaultCommands;
    }
    emit.state(initialPatch);
    const disablesBuiltinTools = Array.isArray(ctx.workspace?.tools) && ctx.workspace.tools.length === 0;
    const sdkServerSet = new Set((Array.isArray(ctx.sdkServers) ? ctx.sdkServers : []).filter((name) => typeof name === "string" && name.length > 0));
    function configuredMcpNames() {
      if (opts.skipMcpServers)
        return [];
      const names = [];
      const seen = new Set;
      for (const server of ctx.mcpServers ?? []) {
        if (server && typeof server.name === "string" && server.name.length > 0 && typeof server.url === "string" && server.url.length > 0 && !seen.has(server.name)) {
          seen.add(server.name);
          names.push(server.name);
        }
      }
      if (typeof host?.mcpCall === "function") {
        for (const name of sdkServerSet) {
          if (!seen.has(name)) {
            seen.add(name);
            names.push(name);
          }
        }
      }
      return names;
    }
    function buildMcpServersStatus(status, error) {
      return configuredMcpNames().map((name) => ({
        name,
        status,
        scope: sdkServerSet.has(name) ? "sdk" : "host",
        ...error ? { error } : {}
      }));
    }
    function getResolvedMcp() {
      if (!resolvedMcp) {
        resolvedMcp = resolveSessionMcpServers(ctx);
      }
      return resolvedMcp;
    }
    async function closeResolvedMcp() {
      const current = resolvedMcp;
      resolvedMcp = null;
      if (current) {
        await current.close();
      }
    }
    function flushAssistant() {
      if (!activeAssistantId)
        return;
      emit.assistantDone(activeAssistantId);
      activeAssistantId = null;
      assistantText = "";
    }
    function flushThought() {
      if (!activeThoughtId)
        return;
      const elapsedSec = Math.max(1, Math.round((Date.now() - thoughtStartedAt) / 1000));
      emit.thinkingDone(activeThoughtId, thoughtText, elapsedSec);
      activeThoughtId = null;
      thoughtText = "";
      thoughtStartedAt = 0;
    }
    function flushReplayUser() {
      if (!activeReplayUserId)
        return;
      activeReplayUserId = null;
      replayUserText = "";
    }
    function flushStreaming() {
      flushThought();
      flushAssistant();
      flushReplayUser();
    }
    function clearActivity() {
      if (!activitySet)
        return;
      activitySet = false;
      emit.activity(null);
    }
    function cancelAllApprovals() {
      for (const [reqId, pending] of pendingApprovals) {
        pendingApprovals.delete(reqId);
        emit.interactionResolved(reqId);
        pending.resolve({ outcome: "cancelled" });
      }
    }
    function publishTasks() {
      if (disposed)
        return;
      const tasks = [...subagents.tasks.values()];
      if (managedTasks) {
        for (const term of terminals.values())
          tasks.push(term.task);
      }
      emit.tasks(tasks);
    }
    function terminalChanged(term) {
      if (disposed || !terminals.has(term.id))
        return;
      if (term.toolIds.size) {
        for (const id of term.toolIds) {
          if (term.turnId === activeTurnId || subagents.hasParent(id)) {
            handleToolCallUpdate({ toolCallId: id }, false, term.sessionId);
          }
        }
      } else if (managedTasks) {
        const item = {
          t: "terminal",
          command: term.command,
          output: term.output,
          status: term.status,
          startedAt: term.startedAt,
          background: true
        };
        if (!subagents.standaloneTerminal(term.sessionId, term.itemId, item)) {
          emit.itemUpserted(term.itemId, item);
        }
      }
      if (managedTasks)
        publishTasks();
      if (releasePending && !activeTurnId && !hasRunningTerminals()) {
        releaseClient();
      }
    }
    function hasRunningTerminals() {
      return !!managedTasks && [...terminals.values()].some((term) => !term.exitStatus);
    }
    async function releaseClient() {
      releasePending = genericAcp && !!activeTurnId || hasRunningTerminals() || subagents.hasActiveSession;
      if (releasePending)
        return;
      await stopClient();
      if (!disposed)
        emit.health({ status: "idle" });
    }
    async function cleanupTerminals() {
      releasePending = false;
      const active = [...terminals.values()];
      terminals.clear();
      if (managedTasks && active.length)
        publishTasks();
      await Promise.all(active.map((term) => term.stop()));
    }
    function applyStatePatch(patch, confirmed = true) {
      if (patch.model?.selected !== undefined) {
        currentModel = patch.model.selected;
        if (confirmed)
          serverModel = patch.model.selected;
      }
      if (patch.mode?.options)
        modeOptions = patch.mode.options;
      if (patch.model?.options)
        modelOptions = patch.model.options;
      if (patch.effort?.options)
        effortOptions = patch.effort.options;
      if (patch.effort?.selected !== undefined && confirmed) {
        serverEffort = patch.effort.selected;
      }
      if (patch.mode?.selected !== undefined && confirmed) {
        serverMode = patch.mode.selected;
      }
      if (Object.keys(patch).length > 0) {
        emit.state(patch);
      }
    }
    function hiddenReplay() {
      return genericAcp && loadingHistory && (!!ctx.sessionId || ctx.settings.historyAlreadyShown === "true");
    }
    const subagents = new AcpSubagents(emit, publishTasks, extractContentText, flushStreaming, hiddenReplay);
    function publishTool(id, item, complete = false, toolId = id) {
      if (subagents.attach(toolId, id, item) || hiddenReplay())
        return;
      if (complete)
        emit.itemCompleted(id, item);
      else
        emit.itemUpserted(id, item);
    }
    function handleToolCallUpdate(update, isNew, sessionId) {
      if (isNew && !subagents.hasParent(asString(update.toolCallId ?? update.id))) {
        flushStreaming();
        clearActivity();
      }
      const toolCallId = asString(update.toolCallId ?? update.id) ?? `tool:${++itemSeq}`;
      let call = toolCalls.get(toolCallId);
      if (!call) {
        call = {
          id: toolCallId,
          rawInput: {},
          content: [],
          startedAt: Date.now()
        };
        toolCalls.set(toolCallId, call);
      }
      const meta = asRecord2(asRecord2(update._meta).claudeCode);
      call.name = asString(update.name ?? update.toolName ?? meta.toolName) ?? call.name;
      if (typeof update.kind === "string")
        call.kind = update.kind;
      if (typeof update.title === "string")
        call.title = update.title;
      if (typeof update.status === "string") {
        call.status = update.status;
        if (genericAcp) {
          if (call.status === "succeeded" || call.status === "success")
            call.status = "completed";
          if (call.status === "error")
            call.status = "failed";
        }
      }
      if (update.rawInput && typeof update.rawInput === "object" && !Array.isArray(update.rawInput) && Object.keys(update.rawInput).length > 0) {
        call.rawInput = {
          ...call.rawInput,
          ...update.rawInput
        };
      } else if (update.args && typeof update.args === "object" && !Array.isArray(update.args) && Object.keys(update.args).length > 0) {
        call.rawInput = {
          ...call.rawInput,
          ...update.args
        };
      }
      if (update.rawOutput != null)
        call.rawOutput = update.rawOutput;
      if (Array.isArray(update.content)) {
        call.content = update.content;
      }
      if (Array.isArray(update.locations) && update.locations.length > 0) {
        const firstLoc = asRecord2(update.locations[0]);
        const locPath = asString(firstLoc.path);
        if (locPath)
          call.location = normalizeAcpPath(locPath);
      }
      const rawPath = asString(call.rawInput.path ?? call.rawInput.file_path ?? call.rawInput.filePath ?? call.rawInput.Path ?? call.rawInput.AbsolutePath) ?? call.location;
      const normalizedPath = rawPath ? normalizeAcpPath(rawPath) : undefined;
      let linked = false;
      for (const block of call.content) {
        const rec = asRecord2(block);
        if (rec.type !== "terminal")
          continue;
        const id = asString(rec.terminalId ?? rec.id);
        const term = id ? terminals.get(id) : undefined;
        if (!term || term.sessionId !== sessionId)
          continue;
        if (!term.toolIds.has(toolCallId)) {
          if (managedTasks && !term.toolIds.size && !subagents.standaloneTerminal(term.sessionId, term.itemId)) {
            emit.itemRemoved(term.itemId);
          }
          term.toolIds.add(toolCallId);
          linked = true;
        }
        call.terminals ??= new Map;
        call.terminals.set(term.id, { command: term.command, output: term.output, status: term.status });
      }
      if (call.terminals && Array.isArray(update.content)) {
        for (const id of call.terminals.keys()) {
          if (call.content.some((block) => {
            const rec = asRecord2(block);
            return rec.type === "terminal" && (rec.terminalId ?? rec.id) === id;
          }))
            continue;
          call.terminals.delete(id);
          const term = terminals.get(id);
          if (term?.toolIds.delete(toolCallId))
            terminalChanged(term);
        }
        if (!call.terminals.size)
          call.terminals = undefined;
      }
      const output = toolCallOutput(call);
      if (genericAcp && subagents.delegation(call, mapCommandStatus(call.status), output))
        return;
      const images = toolCallImages(call);
      for (let i = 0;i < call.content.length; i++) {
        const block = call.content[i];
        if (!block || typeof block !== "object")
          continue;
        const rec = block;
        if (rec.type !== "diff")
          continue;
        const diffInfo = buildDiffFromBlock(rec, normalizedPath ?? "file");
        const { fileName, directory } = splitPath(diffInfo.path);
        publishTool(`${toolCallId}:diff:${i}`, {
          t: "diff",
          fileName,
          directory,
          lines: diffInfo.lines,
          added: diffInfo.added,
          removed: diffInfo.removed
        }, false, toolCallId);
        const diffKey = `${toolCallId}:${i}:${diffInfo.path}`;
        const isTerminalStatus = call.status === "completed" || call.status === undefined && !isNew;
        if (!loadingHistory && isTerminalStatus && !emittedDiffs.has(diffKey) && (diffInfo.added > 0 || diffInfo.removed > 0 || diffInfo.isNew)) {
          emittedDiffs.add(diffKey);
          emit.fileEdited({
            path: diffInfo.path,
            added: diffInfo.added,
            removed: diffInfo.removed,
            kind: diffInfo.isNew ? "added" : "modified"
          }, {
            turnId: activeTurnId ?? undefined,
            original: diffInfo.unifiedDiff !== undefined ? { type: "patch", diff: diffInfo.unifiedDiff } : { type: "text", text: diffInfo.oldText ?? null }
          });
        }
      }
      const command = asString(call.rawInput.command ?? call.rawInput.cmd ?? call.rawInput.CommandLine);
      const hasTerminalBlock = call.content.some((b) => b && typeof b === "object" && b.type === "terminal");
      const isMcpTool = Boolean(call.name && (call.name.startsWith("mcp__") || call.name.startsWith("mcp_remote_") || call.name === "call_mcp_tool"));
      if (!isMcpTool && (call.kind === "execute" || call.terminals) && (command || hasTerminalBlock || output !== undefined || call.terminals)) {
        const attached = [...call.terminals?.values() ?? []];
        const cmdText = command ?? attached[0]?.command ?? call.title ?? call.name ?? "command";
        publishTool(toolCallId, {
          t: "terminal",
          command: cmdText,
          output: output ?? "",
          ...call.title && call.title !== cmdText ? { description: call.title } : {},
          status: attached.some((t) => t.status === "running") ? "running" : attached.some((t) => t.status === "failed") ? "failed" : attached.length && mapCommandStatus(call.status) !== "failed" ? "succeeded" : mapCommandStatus(call.status),
          ...managedTasks && attached.length ? { background: true } : {},
          startedAt: call.startedAt
        });
        if (linked && managedTasks)
          publishTasks();
      } else {
        const mappedKind = isMcpTool ? "mcp" : mapToolKind(call.kind);
        const target = call.title ?? (normalizedPath ? splitPath(normalizedPath).fileName : undefined) ?? call.name ?? "tool";
        publishTool(toolCallId, {
          t: "tool",
          kind: mappedKind,
          target,
          ...normalizedPath ? { path: normalizedPath } : {},
          ...call.name ? { tool: call.name, label: call.title ? undefined : call.name } : {},
          callId: toolCallId,
          status: mapToolStatus(call.status),
          ...output !== undefined ? { output } : {},
          ...images.length > 0 ? { images } : {},
          ...Object.keys(call.rawInput).length > 0 ? { input: call.rawInput } : {}
        });
      }
    }
    function handleNotification(method, params) {
      if (method !== "session/update")
        return;
      const update = asRecord2(params.update ?? params);
      const kind = asString(update.sessionUpdate ?? update.type);
      if (!kind)
        return;
      const sessionId = asString(params.sessionId) ?? acpSessionId ?? undefined;
      if (genericAcp && subagents.route(acpSessionId, sessionId, kind, update, handleToolCallUpdate)) {
        if (releasePending && !activeTurnId && !subagents.hasActiveSession && !hasRunningTerminals()) {
          queueMicrotask(() => {
            if (releasePending && !activeTurnId)
              releaseClient();
          });
        }
        return;
      }
      if (hiddenReplay() && ![
        "available_commands_update",
        "config_option_update",
        "config_options_update",
        "current_mode_update",
        "usage_update"
      ].includes(kind))
        return;
      switch (kind) {
        case "agent_message_chunk": {
          flushThought();
          flushReplayUser();
          clearActivity();
          const chunk = extractContentText(update.content ?? update.text);
          if (!activeAssistantId) {
            activeAssistantId = `${activeTurnId ?? "replay"}:msg:${++itemSeq}`;
            assistantText = "";
            emit.assistantStart(activeAssistantId);
          }
          if (chunk.length > 0) {
            const offset = assistantText.length;
            assistantText += chunk;
            emit.textDelta(activeAssistantId, offset, chunk);
          }
          break;
        }
        case "agent_thought_chunk": {
          flushAssistant();
          flushReplayUser();
          clearActivity();
          const chunk = extractContentText(update.content ?? update.text);
          if (!activeThoughtId) {
            activeThoughtId = `${activeTurnId ?? "replay"}:thought:${++itemSeq}`;
            thoughtText = "";
            thoughtStartedAt = Date.now();
            emit.thinkingStart(activeThoughtId);
          }
          if (chunk.length > 0) {
            const offset = thoughtText.length;
            thoughtText += chunk;
            emit.textDelta(activeThoughtId, offset, chunk, thoughtText.length);
          }
          break;
        }
        case "user_message_chunk": {
          flushThought();
          flushAssistant();
          if (activeTurnId && !loadingHistory)
            return;
          const chunk = extractContentText(update.content ?? update.text);
          if (!activeReplayUserId) {
            activeReplayUserId = `replay:user:${++itemSeq}`;
            replayUserText = "";
          }
          replayUserText += chunk;
          emit.itemUpserted(activeReplayUserId, {
            t: "user",
            text: replayUserText
          });
          break;
        }
        case "tool_call":
        case "tool_call_update":
          handleToolCallUpdate(update, kind === "tool_call", sessionId);
          break;
        case "plan": {
          const entries = Array.isArray(update.entries) ? update.entries : [];
          const lines = entries.map((entry) => {
            if (!entry || typeof entry !== "object")
              return null;
            const rec = entry;
            const content = asString(rec.content ?? rec.title ?? rec.text);
            if (!content)
              return null;
            const status = asString(rec.status);
            const box = status === "completed" || status === "done" ? "[x]" : status === "in_progress" ? "[-]" : "[ ]";
            return `- ${box} ${content}`;
          }).filter((l) => l !== null);
          emit.plan(`${activeTurnId ?? "session"}:plan`, {
            path: "",
            round: 1,
            title: asString(update.title) ?? "Plan",
            text: lines.join(`
`),
            status: "drafting"
          });
          break;
        }
        case "available_commands_update": {
          const rawCmds = update.availableCommands ?? update.commands;
          if (!Array.isArray(rawCmds))
            break;
          const commands = [];
          for (const entry of rawCmds) {
            if (!entry || typeof entry !== "object")
              continue;
            const rec = entry;
            const name = asString(rec.name);
            if (!name)
              continue;
            const input = asRecord2(rec.input);
            const hint = asString(rec.argumentHint ?? input.hint);
            commands.push({
              name: name.startsWith("/") ? name.slice(1) : name,
              ...asString(rec.description) ? { description: asString(rec.description) } : {},
              ...hint ? { argumentHint: hint } : {},
              ...genericAcp && rec.type === "skill" ? { isSkill: true } : {},
              ...genericAcp && asString(rec.path) ? { filePath: asString(rec.path) } : {}
            });
          }
          agentCommands = commands;
          emit.state({ commands: genericAcp ? mergeCommands(commands, brief) : commands });
          break;
        }
        case "current_mode_update": {
          const modeId = asString(update.currentModeId ?? update.modeId) ?? null;
          applyStatePatch({ mode: { selected: modeId } });
          break;
        }
        case "config_option_update":
        case "config_options_update": {
          const raw = update.configOptions ?? update.options;
          applyStatePatch(parseConfigOptions(raw, configOptionIds, opts.parseConfigOptions, genericAcp));
          break;
        }
        case "session_info_update": {
          const title = asString(update.title);
          if (title)
            emit.sessionRenamed(title, true);
          break;
        }
        case "usage_update": {
          const windowSize = asNumber(update.size ?? update.contextWindow ?? update.window);
          const used = asNumber(update.used ?? update.totalTokens);
          if (used !== undefined) {
            emit.usage({ window: windowSize ?? 0, used });
          }
          const updateCost = parseUsdCost(update.cost);
          if (updateCost !== undefined) {
            const prev = lastSessionCostUsd ?? 0;
            const changed = lastSessionCostUsd === null || updateCost !== lastSessionCostUsd;
            if (activeTurnId !== null && !loadingHistory) {
              const delta = updateCost >= prev ? updateCost - prev : updateCost;
              if (delta > 0)
                turnCostDeltaUsd += delta;
            }
            lastSessionCostUsd = updateCost;
            if (changed) {
              emit.stats({ costUsd: updateCost });
            }
          }
          if (activeTurnId !== null && !loadingHistory) {
            const hasBreakdown = update.inputTokens !== undefined || update.input_tokens !== undefined || update.outputTokens !== undefined || update.output_tokens !== undefined || update.cachedReadTokens !== undefined || update.cacheReadTokens !== undefined || update.cache_read_tokens !== undefined || update.cache_read_input_tokens !== undefined || update.cachedWriteTokens !== undefined || update.cacheCreationTokens !== undefined || update.cacheWriteTokens !== undefined || update.cache_creation_tokens !== undefined || update.cache_creation_input_tokens !== undefined || update.thoughtTokens !== undefined || update.reasoningTokens !== undefined || update.thought_tokens !== undefined || update.reasoning_tokens !== undefined;
            const rawUpdateUsage = update.usage !== undefined ? update.usage : windowSize !== undefined && !hasBreakdown ? undefined : update;
            const parsedUpdate = parseUsage(rawUpdateUsage);
            if (parsedUpdate && hasTokenFields(parsedUpdate)) {
              const { costUsd: _ignoredCost, ...withoutCost } = parsedUpdate;
              turnUpdateUsage = accumulateUsage(turnUpdateUsage, withoutCost);
            }
          }
          break;
        }
        default:
          break;
      }
    }
    async function handleServerRequest(method, params) {
      if (genericAcp && (method === "fs/read_text_file" || method === "fs/write_text_file")) {
        const session = asString(params.sessionId);
        if (!session || session !== acpSessionId && !subagents.hasSession(session)) {
          throw new AcpError(ACP_INVALID_PARAMS, "Unknown filesystem session");
        }
        const path = asString(params.path);
        if (!path || path.includes("\x00") || !isAbsolute3(path)) {
          throw new AcpError(ACP_INVALID_PARAMS, "Expected an absolute path on the Agent host");
        }
        if (method === "fs/write_text_file" && typeof params.content !== "string") {
          throw new AcpError(ACP_INVALID_PARAMS, "Expected text content");
        }
      }
      switch (method) {
        case "session/request_permission": {
          if (cancelled || disposed)
            return { outcome: { outcome: "cancelled" } };
          const rawOptions = Array.isArray(params.options) ? params.options : [];
          const options = rawOptions.map((entry) => {
            if (!entry || typeof entry !== "object")
              return null;
            const rec = entry;
            const optionId = asString(rec.optionId ?? rec.id);
            if (!optionId)
              return null;
            return {
              optionId,
              name: asString(rec.name ?? rec.label) ?? optionId,
              kind: asString(rec.kind)?.replaceAll("-", "_")
            };
          }).filter((o) => o !== null);
          const toolCall = asRecord2(params.toolCall);
          const rawInput = asRecord2(toolCall.rawInput ?? toolCall.raw_input ?? toolCall.input ?? toolCall.args);
          const requestTitle = asString(toolCall.title ?? params.title);
          const title = requestTitle ?? "Allow tool execution";
          const toolName = asString(toolCall.name ?? toolCall.kind ?? params.toolName) ?? "tool";
          const reason = asString(params.reason);
          let preview;
          const content = Array.isArray(toolCall.content) ? toolCall.content : [];
          const previous = toolCalls.get(asString(toolCall.toolCallId) ?? "");
          const commandChoice = toolCall.kind === "command" || toolCall.kind === "slash_command" || (!toolCall.kind || toolCall.kind === "other") && title.startsWith("/");
          const asksUser = [
            title,
            toolName,
            toolCall.toolName,
            params.toolName,
            rawInput.name,
            asRecord2(asRecord2(toolCall._meta).claudeCode).toolName,
            previous?.name,
            previous?.title
          ].some((name) => typeof name === "string" && /(?:askuser|askuserquestion|requestuserinput)$/.test(name.toLowerCase().replace(/[^a-z]/g, "")));
          const prompt = content.map(extractContentText).filter(Boolean).join(`

`);
          const kinds = options.map((option) => option.kind);
          const question = genericAcp && (commandChoice || asksUser || kinds.some((kind) => !kind || !/^(allow|reject)_(once|always)$/.test(kind)) || new Set(kinds).size !== kinds.length || toolCall.kind === "other" && prompt.length > 0 && !kinds.some((kind) => kind?.startsWith("reject_")));
          if (question && !options.length)
            return { outcome: { outcome: "cancelled" } };
          const diffBlock = content.find((b) => b && typeof b === "object" && b.type === "diff");
          if (diffBlock) {
            const diffInfo = buildDiffFromBlock(diffBlock, "file");
            preview = {
              type: "diff",
              path: diffInfo.path,
              lines: diffInfo.lines
            };
          } else {
            const cmd = asString(rawInput.command ?? rawInput.cmd ?? rawInput.CommandLine);
            if (cmd || toolCall.kind === "execute") {
              preview = {
                type: "command",
                command: cmd ?? title,
                description: cmd && title !== cmd ? title : undefined
              };
            } else if (Object.keys(rawInput).length > 0) {
              preview = {
                type: "text",
                text: JSON.stringify(rawInput, null, 2)
              };
            }
          }
          const alwaysOption = options.find((o) => o.kind === "allow_always");
          const requestId = `acp-perm:${++permSeq}`;
          const outcome = await new Promise((resolvePromise) => {
            pendingApprovals.set(requestId, {
              options,
              question,
              resolve: resolvePromise
            });
            if (question) {
              const questionTitle = requestTitle ?? (commandChoice ? "Choose a command" : "Choose an option");
              emit.interactionRequested({
                type: "question",
                id: requestId,
                title: commandChoice ? "Choose a command" : questionTitle,
                questions: [{
                  header: commandChoice ? "Command" : questionTitle,
                  prompt: prompt || questionTitle,
                  options: options.map((option) => ({ label: option.name })),
                  allowOther: false
                }]
              });
              return;
            }
            emit.interactionRequested({
              type: "approval",
              id: requestId,
              title,
              toolName,
              ...reason ? { reason } : {},
              ...preview ? { preview } : {},
              ...alwaysOption ? { alwaysAllowLabel: alwaysOption.name } : {}
            });
          });
          return { outcome };
        }
        case "fs/read_text_file": {
          if (disablesBuiltinTools) {
            throw new AcpError(ACP_PATH_FORBIDDEN, DISABLED_LOCAL_TOOL_MESSAGE);
          }
          const rawPath = asString(params.path);
          if (!rawPath) {
            throw new AcpError(ACP_INTERNAL_ERROR, "fs/read_text_file missing path");
          }
          const resolved = resolveReadablePath(workspaceRoot, rawPath, brief, ctx.handoffDir, workspaceFolders);
          let text = readFileSync2(resolved, "utf-8");
          const startLine = asNumber(params.line);
          const limit = asNumber(params.limit);
          if (startLine !== undefined || limit !== undefined) {
            const allLines = text.split(`
`);
            const from = Math.max(0, (startLine ?? 1) - 1);
            const sliced = limit !== undefined ? allLines.slice(from, from + Math.max(0, limit)) : allLines.slice(from);
            text = sliced.join(`
`);
          }
          return { content: text };
        }
        case "fs/write_text_file": {
          if (disablesBuiltinTools) {
            throw new AcpError(ACP_PATH_FORBIDDEN, DISABLED_LOCAL_TOOL_MESSAGE);
          }
          const rawPath = asString(params.path);
          if (!rawPath) {
            throw new AcpError(ACP_INTERNAL_ERROR, "fs/write_text_file missing path");
          }
          const content = typeof params.content === "string" ? params.content : "";
          const resolved = resolveWorkspacePath(workspaceRoot, rawPath, workspaceFolders);
          if (genericAcp && (cancelled || loadingHistory)) {
            throw new AcpError(ACP_INTERNAL_ERROR, "Cannot write while inactive");
          }
          const generation = startGen;
          await ctx.beforeEdit(resolved);
          try {
            if (genericAcp && (cancelled || disposed || generation !== startGen)) {
              throw new AcpError(ACP_INTERNAL_ERROR, "Write cancelled during checkpoint");
            }
            mkdirSync(dirname2(resolved), { recursive: true });
            writeFileSync(resolved, textEncoder.encode(content));
          } finally {
            await ctx.afterEdit(resolved);
          }
          return {};
        }
        case "terminal/create":
        case "terminal/output":
        case "terminal/wait_for_exit":
        case "terminal/kill":
        case "terminal/release": {
          if (disablesBuiltinTools) {
            throw new AcpError(ACP_PATH_FORBIDDEN, DISABLED_LOCAL_TOOL_MESSAGE);
          }
          const sessionId = asString(params.sessionId) ?? (genericAcp ? null : acpSessionId);
          if (!sessionId || sessionId !== acpSessionId && !subagents.hasSession(sessionId)) {
            throw new AcpError(ACP_INVALID_PARAMS, "Unknown terminal session");
          }
          if (method === "terminal/create") {
            if (disposed || !client || client.closed || cancelled || loadingHistory || intentionalClose) {
              throw new AcpError(ACP_INTERNAL_ERROR, "Cannot start terminal while inactive");
            }
            const terminalId = `acp-term:${crypto.randomUUID()}`;
            const term2 = new ManagedTerminal(terminalId, sessionId, activeTurnId, params, (cwd) => cwd ? resolveWorkspacePath(workspaceRoot, cwd, workspaceFolders) : workspaceRoot, currentEnv, genericAcp, terminalChanged);
            terminals.set(terminalId, term2);
            terminalChanged(term2);
            return { terminalId };
          }
          const id = asString(params.terminalId);
          const term = id ? terminals.get(id) : undefined;
          if (!term || term.sessionId !== sessionId) {
            throw new AcpError(ACP_INVALID_PARAMS, "Unknown terminalId");
          }
          if (method === "terminal/output") {
            return { output: term.output, truncated: term.truncated, exitStatus: term.exitStatus };
          }
          if (method === "terminal/wait_for_exit")
            return await term.done;
          await term.stop();
          if (method === "terminal/release") {
            terminals.delete(term.id);
            if (managedTasks)
              publishTasks();
          }
          return {};
        }
        default:
          throw new AcpError(ACP_METHOD_NOT_FOUND, `Unsupported ACP client method: ${method}`);
      }
    }
    async function applySettingToServer(activeClient, sessionId, kind, id) {
      const configId = configOptionIds.get(kind);
      if (genericAcp) {
        if (kind === "model" && modelOptions.length && !modelOptions.some((o) => o.id === id)) {
          emit.state({ model: { options: modelOptions, selected: serverModel } });
          return;
        }
        if (kind === "effort" && (!configId || !effortOptions.some((o) => o.id === id))) {
          emit.state({ effort: { options: effortOptions, selected: serverEffort } });
          return;
        }
        if (kind === "mode" && !modeOptions.some((o) => o.id === id)) {
          emit.state({ mode: { options: modeOptions, selected: serverMode } });
          return;
        }
        if (kind === "effort" && serverEffort === id || kind === "mode" && serverMode === id || kind === "model" && serverModel === id)
          return;
      }
      if (configId) {
        const res = await activeClient.request("session/set_config_option", {
          sessionId,
          configId,
          value: id
        });
        if (client !== activeClient)
          return;
        if (res.configOptions !== undefined) {
          applyStatePatch(parseConfigOptions(res.configOptions, configOptionIds, opts.parseConfigOptions, genericAcp));
        }
        return;
      }
      if (kind === "mode") {
        await activeClient.request("session/set_mode", {
          sessionId,
          modeId: id
        });
        if (client === activeClient)
          applyStatePatch({ mode: { selected: id } });
        return;
      }
      if (kind === "model") {
        await activeClient.request("session/set_model", {
          sessionId,
          modelId: id
        });
        if (client === activeClient)
          applyStatePatch({ model: { selected: id } });
        return;
      }
      await activeClient.request("session/set_config_option", {
        sessionId,
        configId: kind,
        value: id
      });
    }
    async function ensureStarted() {
      if (disposed)
        throw new Error("Session has been disposed");
      if (startPromise)
        return startPromise;
      if (client && !client.closed && acpSessionId)
        return;
      const myGen = ++startGen;
      let spawnedClient = null;
      const assertActive = () => {
        if (disposed || myGen !== startGen) {
          throw new Error("Session has been stopped");
        }
      };
      startPromise = (async () => {
        emit.health({ status: "starting" });
        const spec = await resolveLaunch(host, workspaceRoot, desiredSettings, "session", ctx.instanceId);
        assertActive();
        clientProxyKey = JSON.stringify(host.proxyEnv ?? {});
        currentEnv = buildMergedEnv(host, opts, spec.env);
        if (genericAcp) {
          subagents.reset();
          toolCalls.clear();
          agentCommands = [];
          const base = ctx.workspace?.ownPrompt ? {
            ownPrompt: true,
            instructions: ctx.workspace.instructions ?? ctx.brief?.instructions,
            files: [],
            skills: [],
            readable: ctx.brief?.readable,
            directories: ctx.brief?.directories
          } : ctx.brief ?? { instructions: ctx.workspace?.instructions, files: [], skills: [] };
          brief = disablesBuiltinTools ? base : agentBrief(base, spec, ctx.switches);
          emit.state({ commands: mergeCommands(agentCommands, brief) });
        }
        intentionalClose = false;
        serverModel = null;
        serverMode = null;
        serverEffort = null;
        modeOptions = [];
        modelOptions = [];
        effortOptions = [];
        configOptionIds.clear();
        const nextClient = new AcpClient({
          command: spec.command,
          args: spec.args,
          cwd: spec.cwd ?? workspaceRoot,
          env: currentEnv,
          defaultTimeoutMs: DEFAULT_INIT_TIMEOUT_MS,
          onRequest: (method, params) => {
            if (genericAcp || method.startsWith("terminal/"))
              assertActive();
            return handleServerRequest(method, params);
          },
          onNotification: (method, params) => {
            if (!disposed && myGen === startGen)
              handleNotification(method, params);
          },
          onLog: (level, message) => host.log(level, `[${opts.id}] ${message}`)
        });
        spawnedClient = nextClient;
        if (disposed || myGen !== startGen) {
          await nextClient.close();
          throw new Error("Session has been stopped");
        }
        client = nextClient;
        nextClient.onExit((code, stderr) => {
          if (client === nextClient) {
            client = null;
            startPromise = null;
            lastMcpServers = null;
            lastSessionCostUsd = null;
            turnCostDeltaUsd = 0;
            turnUpdateUsage = null;
            cleanupTerminals().catch((error) => host.log("warn", String(error)));
            closeResolvedMcp();
          }
          cancelAllApprovals();
          if (!intentionalClose && !disposed && myGen === startGen) {
            subagents.interrupt();
            emit.health({
              status: "failed",
              message: `${opts.id} exited with code ${code}`,
              ...stderr ? { detail: stderr } : {}
            });
          }
        });
        const initRes = await nextClient.request("initialize", {
          protocolVersion: 1,
          clientCapabilities: {
            ...genericAcp ? {
              subagents: {},
              session: { commands: { skill: {} } },
              _meta: { "subagent-transcript": true }
            } : {},
            fs: { readTextFile: !disablesBuiltinTools, writeTextFile: !disablesBuiltinTools },
            terminal: !disablesBuiltinTools
          },
          clientInfo: opts.initClientInfo ?? {
            name: "baocode",
            version: host.appVersion || "0.1.0"
          }
        });
        assertActive();
        const authMethods = Array.isArray(initRes.authMethods) ? initRes.authMethods.filter((m) => Boolean(m && typeof m === "object")) : [];
        const configuredAuth = asString(host.config.authMethodId);
        if (configuredAuth && authMethods.some((m) => asString(m.id) === configuredAuth)) {
          await nextClient.request("authenticate", { methodId: configuredAuth });
          assertActive();
        }
        const agentCaps = asRecord2(initRes.agentCapabilities);
        promptCaps = agentCaps;
        const instruction = genericAcp && brief && !opts.skipBriefInjection ? systemPrompt(brief, agentCaps, (message) => emit.notice("acp:system-prompt", "warning", message)) : undefined;
        const canLoad = agentCaps.loadSession !== false;
        const resumable = !genericAcp || agentCaps.loadSession === true;
        const requestWithMcpFallback = async (method, baseParams) => {
          assertActive();
          if (instruction)
            baseParams = { ...baseParams, systemPrompt: instruction };
          const allNames = configuredMcpNames();
          const requiresRemoteMcp = (ctx.mcpServers ?? []).some((s) => s?.name === "remote");
          if (requiresRemoteMcp && (opts.skipMcpServers || mcpUnsupportedClients.has(nextClient))) {
            const detail = opts.skipMcpServers ? "MCP servers are disabled for this plugin." : "the CLI previously reported that HTTP MCP servers are unsupported.";
            const msg = `${opts.id} rejected the required "remote" HTTP MCP server and cannot run on a remote SSH workspace without HTTP MCP support: ${detail}`;
            if (allNames.length > 0) {
              lastMcpServers = buildMcpServersStatus("failed", msg);
              emit.state({ mcpServers: lastMcpServers });
            }
            throw new AcpError(ACP_INVALID_PARAMS, msg, {
              remoteMcpRequired: true
            });
          }
          const shouldSendMcp = !opts.skipMcpServers && allNames.length > 0 && !mcpUnsupportedClients.has(nextClient);
          const resolved = shouldSendMcp ? getResolvedMcp() : null;
          const formatted = resolved ? formatAcpMcpServers(resolved.servers) : [];
          try {
            const res = await nextClient.request(method, {
              ...baseParams,
              mcpServers: formatted
            });
            assertActive();
            if (!opts.skipMcpServers && allNames.length > 0) {
              lastMcpServers = mcpUnsupportedClients.has(nextClient) ? buildMcpServersStatus("failed", "Agent does not support HTTP MCP servers") : buildMcpServersStatus("connected");
              emit.state({ mcpServers: lastMcpServers });
            }
            return res;
          } catch (err) {
            if (formatted.length > 0 && isMcpUnsupportedError(err)) {
              const errMsg = err instanceof Error ? err.message : String(err);
              const explicitMcpError = err instanceof AcpError && `${err.message} ${typeof err.data === "string" ? err.data : ""}`.toLowerCase().includes("mcp");
              if (explicitMcpError)
                mcpUnsupportedClients.add(nextClient);
              const hasRemoteMcp = requiresRemoteMcp || formatted.some((s) => s.name === "remote");
              if (hasRemoteMcp) {
                const msg = `${opts.id} rejected the required "remote" HTTP MCP server and cannot run on a remote SSH workspace without HTTP MCP support: ${errMsg}`;
                const fatal = explicitMcpError || method === "session/new";
                if (fatal && allNames.length > 0) {
                  lastMcpServers = buildMcpServersStatus("failed", errMsg);
                  emit.state({ mcpServers: lastMcpServers });
                }
                throw new AcpError(err instanceof AcpError ? err.code : ACP_INVALID_PARAMS, msg, fatal ? { remoteMcpRequired: true } : undefined);
              }
              host.log("warn", `[${opts.id}] ${method} rejected mcpServers (${errMsg}); retrying without MCP servers`);
              const retryRes = await nextClient.request(method, {
                ...baseParams,
                mcpServers: []
              });
              assertActive();
              mcpUnsupportedClients.add(nextClient);
              if (allNames.length > 0) {
                lastMcpServers = buildMcpServersStatus("failed", errMsg);
                emit.state({ mcpServers: lastMcpServers });
              }
              return retryRes;
            }
            throw err;
          }
        };
        const openSession = async () => {
          const resumeId = acpSessionId;
          if (genericAcp && resumeId && !canLoad) {
            throw new Error("This ACP Agent cannot load the saved session.");
          }
          if (resumeId && canLoad) {
            lastSessionCostUsd = null;
            loadingHistory = true;
            emit.state({ loadingHistory: true });
            try {
              const loadRes = await requestWithMcpFallback("session/load", {
                sessionId: resumeId,
                cwd: workspaceRoot
              });
              flushStreaming();
              acpSessionId = asString(loadRes.sessionId) ?? resumeId;
              briefInjectedSessions.add(acpSessionId);
              const patch2 = parseSessionMetadata(loadRes, configOptionIds, opts.parseConfigOptions, genericAcp);
              patch2.sessionId = acpSessionId;
              patch2.loadingHistory = false;
              if (genericAcp)
                delete desiredSettings.mode;
              applyStatePatch(patch2);
              return;
            } catch (err) {
              flushStreaming();
              emit.state({ loadingHistory: false });
              assertActive();
              if (genericAcp)
                throw err;
              if (err instanceof AcpError && (err.closed || err.code === -32000 || err.data !== null && typeof err.data === "object" && err.data.remoteMcpRequired === true)) {
                throw err;
              }
              host.log("warn", `[${opts.id}] session/load failed (${String(err)}); starting a new session`);
              acpSessionId = null;
            } finally {
              loadingHistory = false;
            }
          }
          lastSessionCostUsd = null;
          const newRes = await requestWithMcpFallback("session/new", {
            cwd: workspaceRoot
          });
          acpSessionId = asString(newRes.sessionId) ?? null;
          transientSession = !resumable;
          const patch = parseSessionMetadata(newRes, configOptionIds, opts.parseConfigOptions, genericAcp);
          if (acpSessionId) {
            if (resumable)
              patch.sessionId = acpSessionId;
            if (instruction || genericAcp && brief?.ownPrompt)
              briefInjectedSessions.add(acpSessionId);
          }
          applyStatePatch(patch);
        };
        try {
          await openSession();
        } catch (err) {
          if (err instanceof AcpError && err.code === -32000 && authMethods.length === 1) {
            const methodId = asString(authMethods[0].id);
            if (methodId) {
              await nextClient.request("authenticate", { methodId });
              assertActive();
              await openSession();
            } else {
              throw err;
            }
          } else {
            throw err;
          }
        }
        assertActive();
        if (acpSessionId) {
          for (const [kind, value] of Object.entries(desiredSettings)) {
            assertActive();
            if (!value || kind === "endFallback")
              continue;
            if (kind === "model" && value === serverModel)
              continue;
            if (kind === "mode" && value === serverMode)
              continue;
            try {
              await applySettingToServer(nextClient, acpSessionId, kind, value);
            } catch (err) {
              host.log("debug", `[${opts.id}] Initial setting ${kind}=${value} ignored: ${String(err)}`);
            }
          }
        }
        assertActive();
        if (mcpUnsupportedClients.has(nextClient)) {
          await closeResolvedMcp();
        }
        emit.health({ status: "ready" });
      })().catch(async (err) => {
        if (myGen === startGen)
          startPromise = null;
        const targetClient = spawnedClient ?? (myGen === startGen ? client : null);
        const detail = targetClient?.getStderr();
        const message = err instanceof Error ? err.message : String(err);
        if (targetClient && !targetClient.closed) {
          intentionalClose = true;
          await targetClient.close();
        }
        if (client === targetClient)
          client = null;
        if (disposed || myGen === startGen) {
          lastMcpServers = null;
          await closeResolvedMcp();
        }
        if (!disposed && myGen === startGen) {
          emit.health({
            status: "failed",
            message,
            ...detail ? { detail } : {}
          });
        }
        throw err;
      });
      return startPromise;
    }
    async function stopClient() {
      clearTurnTimers();
      startGen++;
      configChanges = Promise.resolve();
      intentionalClose = true;
      startPromise = null;
      clientProxyKey = null;
      pendingProxyRestart = false;
      lastMcpServers = null;
      lastSessionCostUsd = null;
      turnCostDeltaUsd = 0;
      turnUpdateUsage = null;
      serverModel = null;
      serverMode = null;
      cancelAllApprovals();
      const active = client;
      client = null;
      if (transientSession) {
        if (acpSessionId)
          briefInjectedSessions.delete(acpSessionId);
        acpSessionId = null;
      }
      await Promise.all([cleanupTerminals(), active?.close()]);
      await closeResolvedMcp();
    }
    const unsubConfig = typeof host.onConfigUpdated === "function" ? host.onConfigUpdated((update) => {
      if (disposed)
        return;
      const nextProxyKey = JSON.stringify(update.proxyEnv ?? {});
      if (clientProxyKey === null || nextProxyKey === clientProxyKey) {
        return;
      }
      if (!client && !startPromise) {
        clientProxyKey = null;
        return;
      }
      if (activeTurnId !== null) {
        pendingProxyRestart = true;
        return;
      }
      pendingProxyRestart = false;
      stopClient().then(() => {
        if (!disposed)
          emit.health({ status: "idle" });
      }).catch(() => {});
    }) : null;
    return {
      async prepare() {
        releasePending = false;
        await ensureStarted();
      },
      release: releaseClient,
      async stopTask(taskId) {
        const term = terminals.get(taskId);
        if (!managedTasks || !term)
          throw new AcpError(ACP_INVALID_PARAMS, "Unknown terminal task");
        await term.stop();
      },
      async restart() {
        await stopClient();
        await ensureStarted();
      },
      async send(turn) {
        if (seenTurns.has(turn.id))
          return;
        releasePending = false;
        seenTurns.add(turn.id);
        activeTurnId = turn.id;
        cancelled = false;
        turnCostDeltaUsd = 0;
        turnUpdateUsage = null;
        const startedAt = Date.now();
        emit.turnStarted(turn.id);
        emit.userMessage(turn.id, turn);
        activitySet = true;
        emit.activity("waiting", startedAt);
        try {
          await ensureStarted();
          await configChanges;
          if (cancelled || disposed) {
            flushStreaming();
            clearActivity();
            cancelAllApprovals();
            const finishedAt2 = Date.now();
            if (!disposed) {
              emit.turnEnded(turn.id, {
                interrupted: true,
                workedMs: finishedAt2 - startedAt,
                finishedAt: finishedAt2
              });
            }
            return;
          }
          if (!client || !acpSessionId) {
            throw new Error("ACP session failed to initialize");
          }
          let reminder = null;
          if (!opts.skipBriefInjection && brief && !briefInjectedSessions.has(acpSessionId)) {
            reminder = formatForeignBriefReminder(brief);
            briefInjectedSessions.add(acpSessionId);
          }
          const isSlashCommand = SLASH_COMMAND_PATTERN.test(turn.text.trimStart());
          const prompt = [];
          if (reminder && !isSlashCommand) {
            prompt.push({ type: "text", text: reminder });
          }
          if (turn.text.length > 0 || !turn.images?.length) {
            if (genericAcp) {
              prompt.push(...promptBlocks(turn.text, agentCommands, brief, promptCaps, acpSessionId, (path) => {
                if (disablesBuiltinTools)
                  throw new Error(DISABLED_LOCAL_TOOL_MESSAGE);
                return readFileSync2(resolveReadablePath(workspaceRoot, path, brief), "utf8");
              }));
            } else {
              prompt.push({ type: "text", text: turn.text });
            }
          }
          if (reminder && isSlashCommand) {
            prompt.push({ type: "text", text: reminder });
          }
          for (const note of turn.notes ?? []) {
            if (note.length > 0)
              prompt.push({ type: "text", text: note });
          }
          for (const image of turn.images ?? []) {
            prompt.push({
              type: "image",
              data: image.data,
              mimeType: image.mediaType
            });
          }
          const result = await client.request("session/prompt", { sessionId: acpSessionId, prompt }, { timeoutMs: 0 });
          flushStreaming();
          clearActivity();
          cancelAllApprovals();
          const stopReason = asString(result.stopReason);
          const interrupted = cancelled || stopReason === "cancelled";
          if (interrupted)
            subagents.interrupt();
          const resultMeta = asRecord2(result._meta);
          const resultUsage = parseUsage(result.usage ?? resultMeta.usage);
          const resultCostUsd = resultUsage?.costUsd ?? parseUsdCost(result.cost) ?? asNumber(result.costUsd ?? result.cost_usd);
          const resultModel = resultUsage?.model ?? normalizeUsageModel(result.model);
          let usage;
          if (hasTokenFields(resultUsage)) {
            usage = { ...resultUsage };
          } else if (turnUpdateUsage && hasTokenFields(turnUpdateUsage)) {
            usage = { ...turnUpdateUsage };
            if (resultUsage?.tokensPerSecond !== undefined) {
              usage.tokensPerSecond = resultUsage.tokensPerSecond;
            }
          } else if (resultUsage) {
            usage = { ...resultUsage };
          }
          const finalCostUsd = resultCostUsd !== undefined ? resultCostUsd : turnCostDeltaUsd > 0 ? turnCostDeltaUsd : undefined;
          if (finalCostUsd !== undefined) {
            usage = { ...usage ?? {}, costUsd: finalCostUsd };
          }
          if (resultModel !== undefined) {
            usage = { ...usage ?? {}, model: resultModel };
          }
          const finishedAt = Date.now();
          emit.turnEnded(turn.id, {
            interrupted,
            workedMs: finishedAt - startedAt,
            ...usage ? { usage } : {},
            finishedAt
          });
        } catch (err) {
          flushStreaming();
          clearActivity();
          cancelAllApprovals();
          if (!disposed)
            subagents.interrupt();
          const finishedAt = Date.now();
          if (!cancelled && !disposed) {
            const msg = err instanceof Error ? err.message : String(err);
            emit.notice(`${turn.id}:error`, "error", msg);
          }
          emit.turnEnded(turn.id, {
            interrupted: true,
            workedMs: finishedAt - startedAt,
            finishedAt
          });
        } finally {
          clearTurnTimers();
          if (activeTurnId === turn.id) {
            activeTurnId = null;
            turnCostDeltaUsd = 0;
            turnUpdateUsage = null;
          }
          if (releasePending && !disposed && !activeTurnId) {
            await releaseClient();
          }
          if (pendingProxyRestart && !disposed && activeTurnId === null) {
            pendingProxyRestart = false;
            stopClient().then(() => {
              if (!disposed)
                emit.health({ status: "idle" });
            }).catch(() => {});
          }
        }
      },
      async cancel() {
        const targetTurnId = activeTurnId;
        cancelled = true;
        subagents.interrupt();
        cancelAllApprovals();
        if (client && !client.closed && acpSessionId && targetTurnId) {
          client.notify("session/cancel", { sessionId: acpSessionId });
        }
        if (targetTurnId && cancelGraceMs > 0 && cancelGraceTimer === null) {
          cancelGraceTimer = setTimeout(() => {
            cancelGraceTimer = null;
            if (disposed || activeTurnId !== targetTurnId)
              return;
            stopClient();
          }, cancelGraceMs);
          cancelGraceTimer.unref?.();
        }
      },
      answer(requestId, answer) {
        const pending = pendingApprovals.get(requestId);
        if (!pending)
          return;
        pendingApprovals.delete(requestId);
        emit.interactionResolved(requestId);
        if (pending.question && answer.type === "question") {
          const pick = answer.skipped ? undefined : answer.picks[0]?.[0];
          const option = pick === undefined ? pending.options.find((o) => o.kind === "reject_once") : pending.options.find((o) => o.name === pick) ?? pending.options.find((o) => o.optionId === pick);
          pending.resolve(option ? { outcome: "selected", optionId: option.optionId } : { outcome: "cancelled" });
        } else if (!pending.question && answer.type === "approval") {
          pending.resolve(selectPermissionOption(pending.options, answer.decision));
        } else {
          pending.resolve({ outcome: "cancelled" });
        }
      },
      async select(kind, id, model) {
        if (kind === "endFallback")
          return;
        const normalizedKind = kind === "context" ? "contextSize" : kind;
        desiredSettings[normalizedKind] = id;
        if (model && model !== currentModel) {
          desiredSettings.model = model;
        }
        if (!client || client.closed || !acpSessionId) {
          if (normalizedKind === "model") {
            applyStatePatch({ model: { selected: id } }, false);
          }
          if (normalizedKind === "mode") {
            applyStatePatch({ mode: { selected: id } }, false);
          }
          return;
        }
        const generation = startGen;
        const select = async () => {
          await startPromise;
          if (disposed || generation !== startGen || !client || !acpSessionId)
            return;
          if (model && model !== serverModel) {
            await applySettingToServer(client, acpSessionId, "model", model);
          }
          if (generation !== startGen || disposed)
            return;
          if (genericAcp && model && model !== serverModel)
            return;
          await applySettingToServer(client, acpSessionId, normalizedKind, id);
        };
        if (!genericAcp)
          return select();
        configChanges = configChanges.then(select).catch((err) => {
          if (generation !== startGen || disposed)
            return;
          emit.state({
            mode: { selected: serverMode },
            model: { selected: serverModel },
            effort: { selected: serverEffort }
          });
          emit.notice(`acp_config_error:${++itemSeq}`, "warning", `Could not change ACP configuration: ${String(err)}`);
        });
        return configChanges;
      },
      mcp(params) {
        if (params.action === "refresh") {
          const servers = lastMcpServers !== null ? lastMcpServers : buildMcpServersStatus("pending");
          emit.state({ mcpServers: servers });
          return { servers };
        }
        return { ok: false };
      },
      async dispose() {
        disposed = true;
        unsubConfig?.();
        await stopClient();
      }
    };
  }
  return {
    ...opts.capabilities ? { capabilities: opts.capabilities } : {},
    checkHealth,
    ...catalog ? { catalog } : {},
    createSession
  };
}
export {
  formatForeignBriefReminder2 as formatForeignBriefReminder,
  formatAcpMcpServers,
  createAcpKernel,
  AcpError,
  AcpClient,
  ACP_TIMEOUT_CODE,
  ACP_METHOD_NOT_FOUND,
  ACP_INVALID_PARAMS,
  ACP_INTERNAL_ERROR,
  ACP_CLOSED_CODE
};
