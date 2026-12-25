import type {
  AgentItem, ChatItem, CommandStatus, KernelTask, SessionEmitter,
} from "@baocode/kernel-sdk";

type Update = Record<string, unknown>;
type ToolUpdate = (update: Update, isNew: boolean, sessionId: string | undefined) => void;

interface ChildSession {
  id: string;
  parent: string;
  title?: string;
  description?: string;
  closed?: boolean;
  active?: boolean;
  hasPrompt?: boolean;
  userMessageId?: string;
}

interface Agent {
  item: AgentItem;
  children: Map<string, ChatItem>;
  parent?: string;
  stream?: { key: string; messageId?: string };
  prompt?: string;
}

function str(value: unknown): string | undefined {
  return typeof value === "string" ? value : undefined;
}

/** Owns the two ACP child session protocols and Claude's tool-based delegations.
 * Only root snapshots cross the plugin boundary. Child ids are local to the
 * session that announced them, including later patches without parent metadata.
 */
export class AcpSubagents {
  readonly tasks = new Map<string, KernelTask>();
  private readonly agents = new Map<string, Agent>();
  private readonly sessions = new Map<string, ChildSession>();
  private readonly parents = new Map<string, string>();
  private readonly messages = new Map<string, { sender?: string; recipient?: string; text: string }>();
  private nextId = 0;

  constructor(
    private readonly emit: SessionEmitter,
    private readonly publishTasks: () => void,
    private readonly text: (content: unknown) => string,
    private readonly flushRoot: () => void,
    private readonly hiddenReplay: () => boolean,
  ) {}

  get hasActiveSession(): boolean {
    return [...this.sessions.values()].some(s => s.active);
  }

  hasSession(id: string): boolean {
    const child = this.sessions.get(id);
    return !!child && !child.closed;
  }

  hasParent(id?: string): boolean {
    return !!id && this.parents.has(id);
  }

  private ensure(id: string): Agent {
    let agent = this.agents.get(id);
    if (!agent) {
      agent = {
        item: { t: "agent", id, description: "Subagent", status: "running", startedAt: Date.now() },
        children: new Map(),
      };
      this.agents.set(id, agent);
    }
    return agent;
  }

  private publish(id: string): void {
    const visited = new Set<string>();
    while (!visited.has(id)) {
      visited.add(id);
      const agent = this.ensure(id);
      const item = { ...agent.item, children: [...agent.children.values()] };
      this.tasks.set(id, {
        id, toolUseId: id, description: item.description, kind: "agent",
        status: item.status!, startedAt: item.startedAt!,
        background: true, stoppable: false, summary: item.result ?? item.activity,
      });
      if (!agent.parent) {
        if (!this.hiddenReplay()) this.emit.agent(id, item);
        break;
      }
      id = agent.parent;
      this.ensure(id).children.set(item.id!, item);
    }
    if (!this.hiddenReplay()) this.publishTasks();
  }

  private status(agent: Agent, status: CommandStatus): void {
    const prev = agent.item;
    const running = status === "running";
    agent.item = {
      ...prev, status,
      startedAt: running && prev.status !== status ? Date.now() : prev.startedAt,
      duration: running ? undefined : prev.duration ?? Date.now() - prev.startedAt!,
    };
    agent.stream = undefined;
  }

  interrupt(): void {
    for (const child of this.sessions.values()) child.active = false;
    for (const [id, agent] of this.agents) {
      if (agent.item.status !== "running") continue;
      this.status(agent, "failed");
      this.publish(id);
    }
  }

  reset(): void {
    this.sessions.clear();
    this.agents.clear();
    this.messages.clear();
    this.parents.clear();
    this.tasks.clear();
  }

  private state(child: ChildSession, state: unknown): void {
    const snapshot = state as Update | null;
    child.active = snapshot?.state === "running" || snapshot?.state === "requires_action";
    const status = snapshot?.state === "idle"
      ? ["cancelled", "error", "refusal"].includes(String(snapshot.stopReason)) ? "failed" : "succeeded"
      : "running";
    child.userMessageId = undefined;
    this.status(this.ensure(child.id), status);
  }

  private announce(root: string | null, parent: string, kind: string, update: Update): void {
    const standard = kind === "subagent_update";
    const session = str(standard ? update.sessionId : update.subagentSessionId);
    if (!session || session === root || session === parent) return;
    let child = this.sessions.get(session);
    if (child && (child.parent !== parent || child.closed)) return;
    if (kind === "subagent_state_update") {
      if (!child || !["completed", "cancelled", "failed", "disconnected"].includes(String(update.state))) return;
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
      if ("title" in update) child.title = str(update.title);
      if ("description" in update) child.description = str(update.description);
      if ("state" in update) this.state(child, update.state);
    } else {
      child.title = str(update.name) ?? child.title;
      if (!child.hasPrompt) agent.item.prompt = str(update.task) ?? agent.item.prompt;
    }
    agent.item.description = child.title ?? child.description ?? "Subagent";
    agent.item.activity = child.description;
    this.publish(child.id);
  }

  private message(session: string, child: ChildSession | undefined, update: Update, chunk: boolean): void {
    const id = str(update.messageId);
    if (!id) return;
    const key = "acp_session_message_" + JSON.stringify([session, id]);
    const message = this.messages.get(key) ?? { text: "" };
    message.sender = str(update.senderSessionId) ?? message.sender;
    message.recipient = str(update.recipientSessionId) ?? message.recipient;
    if (chunk) message.text += this.text(update.content);
    else if ("content" in update) message.text = this.text(update.content);
    this.messages.set(key, message);
    const item: ChatItem = message.sender === session ? { t: "text", text: message.text }
      : message.recipient === session ? { t: "user", text: message.text }
      : { t: "notice", kind: "info", text: message.text };
    if (!child) {
      if (this.hiddenReplay()) return;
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

  private dialogue(id: string, kind: string, update: Update): void {
    const text = this.text(update.content ?? update.text);
    if (!text) return;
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

  /** Return true for every consumed or foreign update. Only root events fall through. */
  route(root: string | null, session: string | undefined, kind: string, update: Update, tool: ToolUpdate): boolean {
    const child = session ? this.sessions.get(session) : undefined;
    if (child?.closed || (root && session && root !== session && !child)) return true;
    if (kind === "subagent_update" || kind === "subagent_spawned" || kind === "subagent_state_update") {
      if (session) this.announce(root, session, kind, update);
      return true;
    }
    if (kind === "session_message" || kind === "session_message_chunk") {
      if (session) this.message(session, child, update, kind === "session_message_chunk");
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
          messageId: child.userMessageId, content: update.content,
          senderSessionId: child.parent, recipientSessionId: session,
        }, true);
        return true;
      }
      child.userMessageId = undefined;
    }
    const scoped = (id: string) => child ? "acp_child_tool_" + JSON.stringify([session, id]) : id;
    const meta = (update._meta as Update | undefined)?.claudeCode as Update | undefined;
    const parentTool = str(meta?.parentToolUseId ?? update.parentToolUseId);
    const parent = parentTool ? scoped(parentTool) : child?.id;
    if (kind === "tool_call" || kind === "tool_call_update") {
      const id = scoped(str(update.toolCallId ?? update.id) || "tool:" + ++this.nextId);
      const owner = this.parents.get(id) ?? parent;
      if (owner && !this.parents.has(id)) {
        for (let p: string | undefined = owner; p; p = this.agents.get(p)?.parent) {
          if (p === id) return true;
        }
        this.parents.set(id, owner);
        const agent = this.ensure(owner);
        agent.stream = undefined;
        if (child && owner !== child.id) agent.parent ??= child.id;
      }
      tool({ ...update, toolCallId: id }, kind === "tool_call", session);
      return true;
    }
    if (!parent) return false;
    if (kind === "agent_message_chunk" || kind === "agent_thought_chunk" || kind === "user_message_chunk") {
      if (child && parent !== child.id) this.ensure(parent).parent ??= child.id;
      this.dialogue(parent, kind, update);
    }
    return true;
  }

  delegation(call: { id: string; name?: string; kind?: string; title?: string; rawInput: Update },
    status: CommandStatus, output?: string): boolean {
    const { id, rawInput: input } = call;
    if (!this.agents.has(id) && ![call.kind, call.name].some(s => /^(agent|task)$/i.test(s ?? ""))) return false;
    const parent = this.parents.get(id);
    const agent = this.ensure(id);
    if (parent && parent !== agent.parent) {
      if (agent.parent) this.ensure(agent.parent).children.delete(id);
      if (this.tasks.has(id) && !this.hiddenReplay()) this.emit.itemRemoved(id);
      agent.parent = parent;
    }
    this.status(agent, status);
    agent.item = {
      ...agent.item,
      description: str(input.description) ?? call.title ?? agent.item.description,
      prompt: agent.prompt ?? str(input.prompt),
      agentType: str(input.subagent_type), model: str(input.model),
      background: input.run_in_background === true,
      result: status === "running" ? undefined : output ?? agent.item.result,
    };
    this.publish(id);
    return true;
  }

  standaloneTerminal(sessionId: string, id: string, item?: ChatItem): boolean {
    const child = this.sessions.get(sessionId);
    if (!child) return false;
    if (child.closed) return true;
    const agent = this.ensure(child.id);
    if (item) {
      if (!agent.children.has(id)) agent.stream = undefined;
      agent.children.set(id, item);
    } else if (!agent.children.delete(id)) {
      return true;
    }
    this.publish(child.id);
    return true;
  }

  attach(toolId: string, id: string, item: ChatItem): boolean {
    const parent = this.parents.get(toolId);
    if (!parent) return false;
    const agent = this.ensure(parent);
    const first = !agent.children.has(id);
    agent.children.set(id, item);
    if (item.t === "tool" || item.t === "terminal") {
      if (first) agent.item.toolUses = (agent.item.toolUses ?? 0) + 1;
      agent.item.activity = item.t === "tool" ? item.target : item.command;
      agent.item.lastTool = item.t === "tool" ? item.tool ?? item.target : item.command;
    }
    this.publish(parent);
    return true;
  }
}
