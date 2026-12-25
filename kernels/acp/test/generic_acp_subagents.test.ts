import { expect, test } from "bun:test";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type { AgentItem, ChatItem, KernelEvent, KernelHostContext, KernelSessionContext, KernelTask } from "@baocode/kernel-sdk";
import genericAcp from "../../plugins/generic-acp/src/index.ts";

const agent = String.raw`
const send = msg => console.log(JSON.stringify({jsonrpc:"2.0", ...msg}));
const play = steps => {
  for (const [sessionId, update] of steps) send({method:"session/update", params:{sessionId, update}});
};
for await (const line of console) {
  const {method,id,params} = JSON.parse(line);
  let result = {};
  if (method === "initialize") {
    const caps = params.clientCapabilities;
    if (!caps.subagents || !caps._meta?.["subagent-transcript"]) process.exit(2);
    result = {protocolVersion:1, agentCapabilities:{loadSession:true}};
  }
  if (method === "session/load") play(JSON.parse(process.env.REPLAY));
  if (method === "session/new" || method === "session/load") result = {sessionId:"root"};
  if (method === "session/prompt") {
    play(JSON.parse(params.prompt.at(-1).text));
    if (params.prompt.at(-1).text.includes("trigger_error")) {
      send({id,error:{code:-32000,message:"prompt interrupted"}});
      continue;
    }
    result = {stopReason:"end_turn"};
  }
  if (id != null) send({id, result});
}
`;

type Update = Record<string, unknown>;
type Step = [string, Update];
const step = (update: Update, session = "root"): Step => [session, update];
const text = (text: string, session = "root", extra: Update = {}) => step({
  sessionUpdate: "agent_message_chunk", messageId: "shared", content: { type: "text", text }, ...extra,
}, session);
const parent = (parentToolUseId: string) => ({ _meta: { claudeCode: { parentToolUseId } } });
const spawn = (id: string, state = "running", session = "root") => step({
  sessionUpdate: "subagent_update", sessionId: id, title: id, state: { state },
}, session);
const childId = (id: string) => "acp_session_" + JSON.stringify(id);

async function open(replay?: Step[], hidden = false) {
  const events: KernelEvent[] = [];
  const items = new Map<string, ChatItem>();
  let tasks: KernelTask[] = [];
  const emit = createSessionEmitter(e => {
    events.push(e);
    if (e.type === "itemUpserted") items.set(e.id, e.item);
    if (e.type === "itemRemoved") items.delete(e.id);
    if (e.type === "tasks") tasks = e.tasks;
  }, () => {});
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: {isRemote:false}, log() {},
    resolveAcpLaunch: () => ({ command: process.execPath, args: ["-e",agent], env: {REPLAY:JSON.stringify(replay ?? [])} }),
  } as unknown as KernelHostContext;
  const session = await genericAcp.createSession({
    instanceId:"test", host, hostInfo:host.hostInfo, cwd:process.cwd(), emit,
    settings:{acpAgentId:"local", historyAlreadyShown:String(hidden)},
    ...(replay ? {resume: {id:"root", cwd:process.cwd(), title:"", updatedAt:0}} : {}),
    mcpServers:[], sdkServers:[], emitStream() {}, beforeEdit:async () => {}, afterEdit:async () => {},
  } as KernelSessionContext);
  await session.prepare!(emit);
  return {
    events, items, session, get tasks() {return tasks;},
    agent: (id: string) => items.get(id) as AgentItem,
    send: (...steps: Step[]) => session.send({id:"turn",text:JSON.stringify(steps)},emit),
  };
}

test("Generic ACP merges nested Claude tools without interrupting main text or forwarding child state", async () => {
  const h = await open();
  try {
    await h.send(
      step({sessionUpdate:"tool_call",toolCallId:"outer",_meta:{claudeCode:{toolName:"Task"}},
        rawInput:{description:"Review",prompt:"Inspect",subagent_type:"Explore",model:"one"}}),
      text("main "), text("first ","root",parent("inner")),
      step({sessionUpdate:"tool_call",toolCallId:"inner",name:"Agent",...parent("outer")}),
      step({sessionUpdate:"tool_call",toolCallId:"read",name:"Read",kind:"read",title:"Read file",...parent("inner")}),
      step({sessionUpdate:"tool_call_update",toolCallId:"read",status:"completed",rawOutput:"source"}),
      text("last", "root", parent("inner")), text("reply"),
      step({sessionUpdate:"usage_update",used:10,size:100,...parent("inner")}),
      step({sessionUpdate:"plan",entries:[{content:"hidden",status:"pending"}],...parent("inner")}),
      step({sessionUpdate:"tool_call_update",toolCallId:"inner",status:"completed",rawOutput:"done"}),
      step({sessionUpdate:"tool_call_update",toolCallId:"outer",status:"completed",rawInput:null,
        content:[{type:"content",content:{type:"text",text:"Found it"}}]}),
      step({sessionUpdate:"tool_call_update",toolCallId:"outer",rawOutput:null}),
    );
    const outer = h.agent("outer");
    expect(outer).toMatchObject({description:"Review",prompt:"Inspect",model:"one",agentType:"Explore",status:"succeeded",result:"Found it"});
    const inner = outer.children![0] as AgentItem;
    expect(inner).toMatchObject({id:"inner",result:"done",toolUses:1});
    expect(inner.children).toMatchObject([{t:"text",text:"first "},{t:"tool",callId:"read",status:"succeeded",output:"source"},{t:"text",text:"last"}]);
    expect(h.items.has("read") || h.items.has("inner")).toBe(false);
    expect(h.tasks).toHaveLength(2);
    expect(h.tasks.every(t => t.status === "succeeded" && t.stoppable === false)).toBe(true);
    const main = h.events.filter(e => e.type === "textDelta");
    expect(new Set(main.map(e => e.id)).size).toBe(1);
    expect(main.map(e => e.text).join("")).toBe("main reply");
    expect(h.events.filter(e => ["usage", "todos"].includes(e.type))).toHaveLength(0);
  } finally { await h.session.dispose!(); }
});

test("Generic ACP isolates native siblings, tool ids, messages, nested sessions and idle transitions", async () => {
  const h = await open();
  try {
    const message = {sessionUpdate:"session_message",messageId:"m",senderSessionId:"root",recipientSessionId:"a"};
    const read = {sessionUpdate:"tool_call",toolCallId:"same",kind:"read"};
    await h.send(
      spawn("a"), spawn("b"), spawn("nested","running","a"), spawn("nested","running","b"), spawn("root","running","a"),
      text("foreign","unknown"), text("nested reply","nested"),
      step({...message,content:[{type:"text",text:"A"}]},"a"),
      step({sessionUpdate:"session_message_chunk",messageId:"m",content:{type:"text",text:"B"}},"a"),
      step({...message, senderSessionId:null},"a"),
      step({...message,content:[{type:"text", text:"root only"}]}),
      step({...read,title:"read a"},"a"),step({...read,title:"read b"},"b"),
      step({sessionUpdate:"tool_call_update",toolCallId:"same",status:"completed",rawOutput:"a only"},"a"),
      text("b one","b"),text(" thought","b",{sessionUpdate:"agent_thought_chunk"}),
      spawn("b","idle"),spawn("b","requires_action"),
      step({sessionUpdate:"state_update",state:"idle",stopReason:"refusal"},"a"),
    );
    expect(h.tasks).toHaveLength(3);
    const a = h.agent(childId("a"));
    expect(a.status).toBe("failed");
    expect(a.children).toMatchObject([{t:"agent", children:[{text:"nested reply"}]},{t:"user",text:"AB"},{t:"tool",target:"read a",status:"succeeded",output:"a only"}]);
    const b = h.agent(childId("b"));
    expect(b.status).toBe("running");
    expect(b.duration).toBeUndefined();
    expect(b.children).toMatchObject([{t:"tool",target:"read b",status:"running"},{t:"text",text:"b one"},{t:"thinking",text:" thought"}]);
    expect([...h.items.values()].filter(i => i.t === "text")).toEqual([{t:"text",text:"root only"}]);
    expect(h.events.some(e => e.type === "textDelta")).toBeFalse();
  } finally { await h.session.dispose!(); }
});

test("Generic ACP prompt failure closes active tasks and preserves completed tasks", async () => {
  const h = await open();
  try {
    await h.send(
      spawn("live"), spawn("nested", "running", "live"),
      step({sessionUpdate:"tool_call",toolCallId:"done",name:"Agent",status:"success",rawOutput:"ok"}),
      text("trigger_error", "nested"),
    );
    expect(h.agent("done")).toMatchObject({status:"succeeded",result:"ok"});
    expect(h.agent(childId("live")).children).toMatchObject([
      {status:"failed",children:[{t:"text",text:"trigger_error"}]},
    ]);
    expect(h.tasks.filter(t => t.status === "failed")).toHaveLength(2);
  } finally { await h.session.dispose!(); }
});

for (const hidden of [false,true]) {
  test("Generic ACP retains legacy associations after replay (already shown = " + hidden + ")", async () => {
    const h = await open([
      step({sessionUpdate:"subagent_spawned",subagentSessionId:"old",task:"delegate",name:"legacy"}),
      step({sessionUpdate:"user_message_chunk",content:{text:"input"}},"old"),text("answer","old"),
      step({sessionUpdate:"tool_call",toolCallId:"r",title:"Historical read",kind:"read"},"old"),
    ], hidden);
    try {
      expect(h.items.has(childId("old"))).toBe(!hidden);
      await h.send(
        step({sessionUpdate:"tool_call_update",toolCallId:"r",status:"completed"},"old"),
        step({sessionUpdate:"subagent_state_update",subagentSessionId:"old",state:"completed"}),
        step({sessionUpdate:"subagent_state_update",subagentSessionId:"old",state:"failed"}),
        text("stale","old"),
      );
      const old = h.agent(childId("old"));
      expect(old.status).toBe("succeeded");
      expect(old.prompt).toBeUndefined();
      expect(old.children).toMatchObject([{t:"user",text:"input"},{t:"text",text:"answer"},{t:"tool",target:"Historical read",status:"succeeded"}]);
    } finally { await h.session.dispose!(); }
  });
}
