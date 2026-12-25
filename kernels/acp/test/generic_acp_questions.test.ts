import { expect, test } from "bun:test";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type {
  InteractionRequest,
  KernelHostContext,
  KernelSession,
} from "@baocode/kernel-sdk";
import generic from "../../plugins/generic-acp/src/index.ts";

const choices = [
  { optionId: "opaque-01", name: "Red", kind: "allow_once" },
  { optionId: "opaque-02", name: "Blue", kind: "allow_once" },
];
const approvals = [
  { optionId: "once", name: "Once", kind: "allow_once" },
  { optionId: "always", name: "Always", kind: "allow_always" },
  { optionId: "no", name: "No", kind: "reject_once" },
];

// Send a series of requests in a single turn and echo the exact RPC replies.
async function runQuestions(
  requests: { id: string | number; toolCall: object; options: object[] }[],
  respond: (request: InteractionRequest, session: KernelSession) => void,
) {
  const script = `
    const requests = ${JSON.stringify(requests)};
    const replies = [];
    let promptId;
    const send = frame => console.log(JSON.stringify({ jsonrpc: "2.0", ...frame }));
    function next() {
      if (requests.length) {
        const { id, toolCall, options } = requests.shift();
        send({ id, method: "session/request_permission", params: { sessionId: "s", toolCall, options } });
      } else {
        send({ method: "session/update", params: { sessionId: "s", update: {
          sessionUpdate: "agent_message_chunk", content: { type: "text", text: JSON.stringify(replies) }
        }}});
        send({ id: promptId, result: { stopReason: "end_turn" } });
      }
    }
    for await (const line of console) {
      const { id, method, result } = JSON.parse(line);
      if (method === "initialize") send({ id, result: { protocolVersion: 1, agentCapabilities: {} } });
      else if (method === "session/new") send({ id, result: { sessionId: "s" } });
      else if (method === "session/prompt") { promptId = id; next(); }
      else if (method && id != null) send({ id, result: {} });
      else if (!method) { replies.push({ id, outcome: result?.outcome }); next(); }
    }
  `;
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: { isRemote: false },
    log() {},
    async resolveAcpLaunch() {
      return { command: process.execPath, args: ["-e", script] };
    },
  } as KernelHostContext;
  const panels: InteractionRequest[] = [];
  const resolved: string[] = [];
  let output = "";
  let session: KernelSession;
  const emit = createSessionEmitter((event) => {
    if (event.type === "interactionRequested") {
      panels.push(event.request);
      respond(event.request, session);
    } else if (event.type === "interactionResolved") {
      resolved.push(event.requestId);
    } else if (event.type === "textDelta") {
      output += event.text;
    }
  }, () => {});
  session = await generic.createSession({
    instanceId: "questions", cwd: process.cwd(), host, hostInfo: host.hostInfo,
    emit, settings: {}, mcpServers: [], sdkServers: [], emitStream() {},
    async beforeEdit() {}, async afterEdit() {},
  });
  try {
    await session.prepare!(emit);
    await session.send({ id: "turn", text: "ask" }, emit);
    expect(resolved).toEqual(panels.map((panel) => panel.id));
    expect(new Set(resolved).size).toBe(panels.length);
    return { panels, replies: JSON.parse(output) };
  } finally {
    await session.dispose!();
  }
}

function selected(id: string | number, optionId: string) {
  return { id, outcome: { outcome: "selected", optionId } };
}

test("repeated AskUser and slash command choices return opaque IDs for the selected labels", async () => {
  const toolCall = {
    kind: "other", title: "Color",
    content: [{ type: "content", content: { type: "text", text: "Which color?" } }],
  };
  const { panels, replies } = await runQuestions([
    { id: 0, toolCall, options: choices },
    { id: "ask", toolCall, options: choices },
    { id: 3, toolCall: { title: "/select" }, options: approvals },
    { id: 4, toolCall: { kind: "slash_command", title: "Pick" }, options: approvals },
    { id: 5, toolCall: { kind: "command", title: "Choose" }, options: approvals },
  ], (request, session) => {
    const label = request.title === "Color" ? "Blue" : "Always";
    session.answer!(request.id, { type: "question", picks: [[label]] });
  });
  expect(panels[0]).toMatchObject({
    type: "question", title: "Color",
    questions: [{ header: "Color", prompt: "Which color?", allowOther: false,
      options: [{ label: "Red" }, { label: "Blue" }] }],
  });
  expect(panels[2]).toMatchObject({ type: "question", title: "Choose a command" });
  expect(replies).toEqual([
    selected(0, "opaque-02"), selected("ask", "opaque-02"),
    selected(3, "always"), selected(4, "always"), selected(5, "always"),
  ]);
});

test("AskUser aliases, metadata and kindless options remain questions; skip selects reject_once", async () => {
  const { panels, replies } = await runQuestions([
    { id: 1, toolCall: { title: "AskUser" }, options: approvals },
    { id: 2, toolCall: { name: "functions.AskUserQuestion" }, options: approvals },
    { id: 3, toolCall: { _meta: { claudeCode: { toolName: "request_user_input" } } }, options: approvals },
    { id: 4, toolCall: { title: "Choose" }, options: [{ optionId: "only", name: "Only" }] },
    { id: 5, toolCall: { kind: "other", content: [{ text: "Proceed?" }] }, options: choices.slice(0, 1) },
  ], (request, session) => {
    session.answer!(request.id, { type: "question", picks: [], skipped: true });
  });
  expect(panels.map((p) => p.type)).toEqual(Array(5).fill("question"));
  expect(replies).toEqual([
    selected(1, "no"), selected(2, "no"), selected(3, "no"),
    { id: 4, outcome: { outcome: "cancelled" } },
    { id: 5, outcome: { outcome: "cancelled" } },
  ]);
});

test("an unknown answer or an approval cannot accidentally select the first option", async () => {
  const toolCall = { title: "AskUser" };
  let first = true;
  const { replies } = await runQuestions([
    { id: 1, toolCall, options: choices },
    { id: 2, toolCall, options: choices },
  ], (request, session) => {
    session.answer!(request.id, first
      ? { type: "question", picks: [["Green"]] }
      : { type: "approval", decision: "allowOnce" });
    first = false;
  });
  expect(replies).toEqual([
    { id: 1, outcome: { outcome: "cancelled" } },
    { id: 2, outcome: { outcome: "cancelled" } },
  ]);
});

test("cancel resolves once, ignores a late answer and declines a racing question", async () => {
  const toolCall = { title: "AskUserQuestion" };
  const { panels, replies } = await runQuestions([
    { id: "pending", toolCall, options: choices },
    { id: 23, toolCall, options: choices },
  ], (request, session) => {
    session.cancel!();
    session.answer!(request.id, { type: "question", picks: [["Blue"]] });
  });
  expect(panels).toHaveLength(1);
  expect(replies).toEqual([
    { id: "pending", outcome: { outcome: "cancelled" } },
    { id: 23, outcome: { outcome: "cancelled" } },
  ]);
});

test("ordinary approvals retain the command preview, always option and deny semantics", async () => {
  const toolCall = { kind: "execute", title: "/bin/ls", rawInput: { command: "ls" } };
  let first = true;
  const { panels, replies } = await runQuestions([
    { id: "approve", toolCall, options: approvals },
    { id: "deny", toolCall, options: approvals },
  ], (request, session) => {
    session.answer!(request.id, { type: "approval", decision: first ? "allowAlways" : "deny" });
    first = false;
  });
  expect(panels[0]).toMatchObject({
    type: "approval", preview: { type: "command", command: "ls" }, alwaysAllowLabel: "Always",
  });
  expect(replies).toEqual([selected("approve", "always"), selected("deny", "no")]);
});
