import { expect, test } from "bun:test";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type { KernelHostContext, KernelSessionContext, KernelStatePatch } from "@baocode/kernel-sdk";
import genericAcp from "../../plugins/generic-acp/src/index.ts";

const agent = String.raw`
const send = data => console.log(JSON.stringify({jsonrpc: "2.0", ...data}));
for await (const line of console) {
  const {id, method, params} = JSON.parse(line);
  const reply = result => send({id, result});
  const update = update => send({method:"session/update", params:{sessionId:params.sessionId, update}});
  if (method === "initialize") {
    reply({protocolVersion:1, agentCapabilities:{loadSession:process.env.TRANSIENT !== "yes"}});
  } else if (method === "session/load") {
    if (params.sessionId !== "saved") {
      send({id,error:{code:-32602,message:"missing session"}});
      continue;
    }
    update({sessionUpdate:"agent_message_chunk", content:{type:"text", text:"old"}});
    update({sessionUpdate:"current_mode_update", currentModeId:"restored"});
    reply({});
  } else if (method === "session/new") {
    reply({sessionId:"new"});
  } else if (method === "session/prompt") {
    update({sessionUpdate:"agent_message_chunk", content:{type:"text", text:params.sessionId}});
    reply({stopReason:"end_turn"});
  } else if (id !== undefined) reply({});
}
`;

test("Generic ACP pages session history, filters other projects and stops at repeated cursors", async () => {
  const script = String.raw`
    for await (const line of console) {
      const { id, method, params } = JSON.parse(line);
      const result = method === "initialize"
        ? { protocolVersion: 1, agentCapabilities: { sessionCapabilities: { list: {} } } }
        : { sessions: [
              { sessionId: params.cursor || "first", cwd: params.cwd, updatedAt: params.cursor ? 2 : 1 },
              { sessionId: "outside", cwd: params.cwd + "/other" },
            ], nextCursor: "second" };
      console.log(JSON.stringify({ jsonrpc: "2.0", id, result }));
    }
  `;
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: { isRemote: false }, log() {},
    resolveAcpLaunch: () => ({ command: process.execPath, args: ["-e", script] }),
  } as unknown as KernelHostContext;
  const rows = await genericAcp.catalog!.sessionsIn!(process.cwd(), host);
  expect(rows.map(row => row.id)).toEqual(["second", "first"]);
});

async function create(resume?: string) {
  const states: KernelStatePatch[] = [];
  const replies: string[] = [];
  const emit = createSessionEmitter(event => {
    if (event.type === "textDelta") replies.push(event.text);
  }, patch => states.push(patch));
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: {isRemote:false}, log() {},
    resolveAcpLaunch: () => ({
      command: process.execPath, args: ["-e", agent], env:{TRANSIENT: resume ? "no" : "yes"},
    }),
  } as unknown as KernelHostContext;
  const session = await genericAcp.createSession({
    instanceId: "probe", sessionId: "local", cwd: process.cwd(), host,
    hostInfo: host.hostInfo, emit, settings:{}, mcpServers:[], sdkServers:[],
    ...(resume ? {resume:{id:resume, cwd:process.cwd(), title:"", updatedAt:0}} : {}),
    emitStream() {}, beforeEdit:async () => {}, afterEdit:async () => {},
  } as KernelSessionContext);
  return {session, emit, states, replies};
}

test("Generic ACP restores session state but does not duplicate shared history on load or restart", async () => {
  const {session, emit, states, replies} = await create("saved");
  try {
    await session.prepare!(emit);
    await session.restart!();
    expect(states.filter(s => s.mode?.selected === "restored")).toHaveLength(2);
    await session.send({id:"t",text:"follow up"},emit);
    expect(replies).toEqual(["saved"]);
  } finally {
    await session.dispose!();
  }
});

test("Generic ACP refuses to replace an unavailable saved session with a blank one", async () => {
  const {session, emit, states} = await create("missing");
  try {
    await expect(session.prepare!(emit)).rejects.toThrow("missing session");
    expect(states.some(s => s.sessionId === "new")).toBe(false);
    expect(states.some(s => s.loadingHistory === false)).toBe(true);
  } finally {
    await session.dispose!();
  }
});

test("Generic ACP never persists a transient Agent session as a resume marker", async () => {
  const {session, emit, states, replies} = await create();
  try {
    await session.prepare!(emit);
    await session.send({id:"t",text:"new"},emit);
    expect(replies).toEqual(["new"]);
    expect(states.some(s => s.sessionId === "new")).toBe(false);
    await session.restart!();
    await session.send({id:"t2",text:"again"},emit);
    expect(replies).toEqual(["new", "new"]);
  } finally {
    await session.dispose!();
  }
});
