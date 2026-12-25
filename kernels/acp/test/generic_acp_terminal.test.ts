import { expect, test } from "bun:test";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type { KernelEvent, KernelHostContext, KernelTask } from "@baocode/kernel-sdk";
import generic from "../../plugins/generic-acp/src/index.ts";
import { ManagedTerminal } from "../src/terminal.ts";

function run(source: string, outputByteLimit: number) {
  return new ManagedTerminal("t", "s", "turn", {
    command: process.execPath, args: ["-e", source], outputByteLimit,
    env: [{ name: "TERM_VALUE", value: "中" }],
  }, () => process.cwd(), {}, true, () => {});
}

test("terminal drains output, handles split control sequences and clips at UTF-8 boundaries", async () => {
  const term = run(
    'process.stdout.write("before\\x1b]52;secret"); await Bun.sleep(25); ' +
    'console.log("more\\x1b\\\\\\x1b[31m" + process.env.TERM_VALUE + "文\\x1b[m")', 5,
  );
  expect(await term.done).toEqual({ exitCode: 0, signal: null });
  expect(term.output).toBe("文\n");
  expect(term.truncated).toBe(true);
  const split = run('process.stdout.write("a\\x1b]52;secret"); await Bun.sleep(25); console.log("more\\x07b")', 256);
  await split.done;
  expect(split.output).toBe("ab\n");
  const empty = run('console.log("gone")', 0);
  await empty.done;
  expect(empty.output).toBe("");
  expect(empty.truncated).toBe(true);
});

test.skipIf(process.platform === "win32")("stopping a shell also stops the process holding its pipes", async () => {
  let started!: () => void;
  const ready = new Promise<void>((resolve) => { started = resolve; });
  const term = new ManagedTerminal("group", "s", null, {
    command: "/bin/sh", args: ["-c", "sleep 15 & echo started; wait"],
  }, () => process.cwd(), process.env, true, (term) => {
    if (term.output.includes("started")) started();
  });
  try {
    await ready;
    await Promise.all([term.stop(), term.stop()]);
    expect(term.status).toBe("failed");
    expect(term.exitStatus?.signal).toBe("SIGTERM");
  } finally { await term.stop(); }
});

test("terminal validates the ACP request before spawning", () => {
  for (const invalid of [
    { cwd: "relative" }, { command: "" }, { args: [null] }, { env: [{ name: "bad=name", value: "" }] },
    { outputByteLimit: -1 }, { outputByteLimit: 0.1 }, { outputByteLimit: 8388609 },
  ]) {
    expect(() => new ManagedTerminal("t", "s", null, { command: process.execPath, ...invalid },
      () => process.cwd(), {}, true, () => {})).toThrow();
  }
});

// An ACP process that creates simultaneous main and child terminal requests.
// Reuse the same tool id deliberately, then echo the RPC replies as text.
const script = `
  let promptId, main, child;
  const send = msg => console.log(JSON.stringify({ jsonrpc: "2.0", ...msg }));
  const rpc = (id, method, params) => send({ id, method: "terminal/" + method, params: { sessionId: "main", ...params } });
  const update = (sessionId, update) => send({ method: "session/update", params: { sessionId, update } });
  const link = (sessionId, terminalId) => update(sessionId, {
    sessionUpdate: "tool_call", toolCallId: "sh", kind: "execute", status: "in_progress",
    content: [{ type: "terminal", terminalId }],
  });
  const replies = {};
  const command = { command: process.execPath, args: ["-e", "console.log('ready'); await Bun.sleep(15000)"] };
  for await (const line of console) {
    const { id, method, result, error, params } = JSON.parse(line);
    if (method === "initialize") send({ id, result: { protocolVersion: 1, agentCapabilities: {} } });
    else if (method === "session/new") send({ id, result: { sessionId: "main" } });
    else if (method === "session/prompt") {
      promptId = id;
      if (params.prompt.at(-1).text === "idle") rpc("idle", "create", command);
      else {
        update("main", { sessionUpdate: "subagent_spawned", subagentSessionId: "child" });
        rpc("bad", "create", { ...command, sessionId: "unknown" });
      }
    } else if (method && id != null) send({ id, result: {} });
    else if (id === "idle") send({ id: promptId, result: { stopReason: "end_turn" } });
    else if (id === "bad") {
      replies.invalid = error?.code;
      rpc("main", "create", command);
    } else if (id === "main") {
      main = result.terminalId;
      link("main", main);
      rpc("child", "create", { ...command, sessionId: "child" });
    } else if (id === "child") {
      child = result.terminalId;
      link("child", child);
      rpc("foreign", "kill", { terminalId: child });
      rpc("wait", "wait_for_exit", { terminalId: main });
    } else if (id === "foreign") replies.foreign = error?.code;
    else if (id === "wait") rpc("read", "output", { terminalId: main });
    else if (id === "read") {
      replies.output = result.output;
      rpc("release", "release", { terminalId: main });
    } else if (id === "release") {
      update("main", { sessionUpdate: "tool_call_update", toolCallId: "sh", status: "completed" });
      rpc("gone", "output", { terminalId: main });
    } else if (id === "gone") {
      replies.gone = error?.code;
      rpc("running", "output", { terminalId: child, sessionId: "child" });
    } else if (id === "running") {
      replies.childRunning = result.exitStatus === null;
      rpc("waitChild", "wait_for_exit", { terminalId: child, sessionId: "child" });
      rpc("releaseChild", "release", { terminalId: child, sessionId: "child" });
    } else if (id === "waitChild" || id === "releaseChild") {
      replies[id] = !error;
      if ("waitChild" in replies && "releaseChild" in replies) {
        update("main", { sessionUpdate: "agent_message_chunk", content: { type: "text", text: JSON.stringify(replies) } });
        send({ id: promptId, result: { stopReason: "end_turn" } });
      }
    }
  }
`;

async function fixture() {
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: { isRemote: false }, log() {},
    async resolveAcpLaunch() { return { command: process.execPath, args: ["-e", script] }; },
  } as KernelHostContext;
  const events: KernelEvent[] = [];
  const states: string[] = [];
  let ready!: (tasks: KernelTask[]) => void;
  const bothReady = new Promise<KernelTask[]>((resolve) => { ready = resolve; });
  const emit = createSessionEmitter((event) => {
    events.push(event);
    if (event.type === "tasks") {
      const commands = event.tasks.filter((t) => t.kind === "command");
      if (commands.length === 2 && commands.every((t) => t.summary === "ready\n" && t.toolUseId)) ready(event.tasks);
    }
  }, (patch) => { if (patch.health) states.push(patch.health.status); });
  const session = await generic.createSession({
    instanceId: "terminals", cwd: process.cwd(), host, hostInfo: host.hostInfo,
    emit, settings: {}, mcpServers: [], sdkServers: [], emitStream() {},
    async beforeEdit() {}, async afterEdit() {},
  });
  return { session, emit, events, bothReady, states };
}

test("Generic ACP keeps child terminals separate, links tools and stops one task without cancelling its sibling", async () => {
  const { session, emit, events, bothReady } = await fixture();
  try {
    const sent = session.send({ id: "turn", text: "parallel" }, emit);
    const tasks = await bothReady;
    expect(tasks.some((t) => t.kind === "agent")).toBe(true);
    const main = tasks.find((t) => t.toolUseId === "sh")!;
    expect(main.stoppable).toBe(true);
    expect(main.background).toBe(true);
    const standaloneId = "acp_terminal_item_" + main.id;
    expect(events.some((e) => e.type === "itemUpserted" && e.id === standaloneId)).toBe(true);
    expect(events.some((e) => e.type === "itemRemoved" && e.id === standaloneId)).toBe(true);
    await session.stopTask!(main.id);
    await sent;
    const answer = events.flatMap((e) => e.type === "textDelta" ? [e.text] : []).join("");
    expect(JSON.parse(answer)).toEqual({
      invalid: -32602, foreign: -32602, gone: -32602, output: "ready\n",
      childRunning: true, releaseChild: true, waitChild: true,
    });
    const rows = events.flatMap((e) => e.type === "itemUpserted" && e.item.t === "terminal" ? [e.item] : []);
    expect(rows.at(-1)?.output).toBe("ready\n");
    expect(rows.at(-1)?.status).toBe("failed");
    expect(events.some((e) => e.type === "itemUpserted" && e.item.t === "agent" &&
      e.item.children?.some((child) => child.t === "terminal" && child.output === "ready\n"))).toBe(true);
  } finally { await session.dispose!(); }
});

test("Generic ACP defers idle release until the last live terminal stops", async () => {
  const { session, emit, events, states } = await fixture();
  try {
    await session.send({ id: "turn", text: "idle" }, emit);
    const task = events.flatMap((e) => e.type === "tasks" ? e.tasks : [])[0];
    expect(task.toolUseId).toBe("acp_terminal_item_" + task.id);
    await session.release!();
    expect(states.at(-1)).toBe("ready");
    await session.stopTask!(task.id);
    for (let i = 0; i < 100 && states.at(-1) !== "idle"; i++) await Bun.sleep(10);
    expect(states.at(-1)).toBe("idle");
  } finally { await session.dispose!(); }
});
