import { expect, test } from "bun:test";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type { KernelHostContext, KernelSessionContext, KernelStatePatch } from "@baocode/kernel-sdk";
import genericAcp from "../../plugins/generic-acp/src/index.ts";

// Respond concurrently so an out-of-order selection or prompt is observable.
const agent = String.raw`
const send = data => console.log(JSON.stringify({jsonrpc: "2.0", ...data}));
const calls = [];
let mode = "read";
let model = "first";
let level = "low";
const modes = [{id: "read", name: "Read"}, {id: "edit", name: "Edit"}];
const config = () => [
  {id: "operation_model", category: "mode", type: "select", currentValue: mode,
   options: modes.map(m => ({value: m.id, name: m.name}))},
  {id: "agent-model", category: "model", type: "select", currentValue: model,
   options: ["first", "second", "third"].map(value => ({value}))},
  ...(model === "third" ? [] : [{id: model + "-level", category: "thought_level",
   type: "select", currentValue: level,
   options: (model === "first" ? ["low", "high"] : ["fast", "deep"]).map(value => ({value}))}]),
];
async function handle({id, method, params}) {
  function reply(result) { send({id, result}); }
  function update(value) { send({method:"session/update", params:{sessionId: "s", update:value}}); }
  if (method === "initialize") return reply({protocolVersion:1, agentCapabilities:{loadSession:true}});
  if (method === "session/new" || method === "session/load") {
    if (process.env.TEST_LEGACY === "yes") {
      return reply({sessionId:"s", modes:{currentModeId:mode, availableModes:modes}});
    }
    return reply({sessionId:"s", configOptions:config()});
  }
  if (method === "session/set_config_option") {
    const {configId, value} = params;
    if (configId === "agent-model") {
      await Bun.sleep(45);
      model = value;
      level = model === "first" ? "low" : "fast";
    }
    if (configId === "operation_model" && value === "edit" && process.env.TEST_REJECT === "yes") {
      return send({id, error: {code: -32602, message: "Mode unavailable"}});
    }
    if (configId === "operation_model") mode = value;
    if (configId.endsWith("-level")) level = value;
    calls.push(configId + "=" + value);
    return reply({configOptions:config()});
  }
  if (method === "session/set_mode") {
    await Bun.sleep(25);
    mode = params.modeId;
    calls.push("legacy=" + mode);
    return reply({});
  }
  if (method === "session/prompt") {
    update({sessionUpdate:"agent_message_chunk", content:{type:"text", text:JSON.stringify(calls)}});
    mode = "read";
    if (process.env.TEST_LEGACY === "yes") {
      update({sessionUpdate:"current_mode_update", currentModeId:mode});
    } else {
      update({sessionUpdate:"config_option_update", configOptions:config()});
    }
    return reply({stopReason:"end_turn"});
  }
  if (id !== undefined) reply({});
}
for await (const line of console) void handle(JSON.parse(line));
`;

async function open(legacy = false, resume = false, reject = false) {
  const states: KernelStatePatch[] = [];
  const replies: string[] = [];
  const emit = createSessionEmitter(event => {
    if (event.type === "textDelta") replies.push(event.text);
  }, state => states.push(state));
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: {isRemote: false}, log() {},
    resolveAcpLaunch: () => ({
      command: process.execPath,
      args: ["-e", agent],
      env: {TEST_LEGACY: legacy ? "yes" : "no", TEST_REJECT: reject ? "yes" : "no"},
    }),
  } as unknown as KernelHostContext;
  const session = await genericAcp.createSession({
    instanceId: "test", cwd: process.cwd(), host, hostInfo: host.hostInfo, emit,
    settings: {acpAgentId: "local", historyAlreadyShown: "true", mode: "edit"},
    ...(resume ? {resume: {id:"s", cwd:process.cwd(), title:"", updatedAt:0}} : {}),
    mcpServers: [], sdkServers: [], emitStream() {},
    beforeEdit: async () => {}, afterEdit: async () => {},
  } as KernelSessionContext);
  await session.prepare!(emit);
  return {
    states, session,
    async prompt(id = "turn") {
      await session.send({id, text:"log"}, emit);
      return JSON.parse(replies.at(-1)!);
    },
  };
}

for (const legacy of [true, false]) {
  test(`Generic ACP ${legacy ? "legacy modes" : "configOptions"} restores and reports mode independently of defaults`, async () => {
    const { states, session, prompt } = await open(legacy, true);
    try {
      const initial = states.find(s => s.mode?.options?.length)?.mode;
      expect(initial?.options?.map(o => o.id)).toEqual(["read", "edit"]);
      expect(initial?.selected).toBe("read");
      const change = session.select!("mode", "edit");
      expect(await prompt()).toEqual([legacy ? "legacy=edit" : "operation_model=edit"]);
      await change;
      expect(states.filter(s => s.mode).map(s => s.mode?.selected)).toEqual(["read", "edit", "read"]);
    } finally {
      await session.dispose!();
    }
  });
}

test("Generic ACP reverts a rejected mode without blocking later prompts", async () => {
  const { states, session, prompt } = await open(false, true, true);
  try {
    await session.select!("mode", "edit");
    expect(states.at(-1)?.mode?.selected).toBe("read");
    expect(await prompt()).toEqual([]);
    await session.select!("model", "second");
    expect(await prompt("retry")).toEqual(["agent-model=second"]);
  } finally {
    await session.dispose!();
  }
});

test("Generic ACP sequences model, valid effort and prompt, dropping stale thought levels", async () => {
  const { session, states, prompt } = await open();
  try {
    const selections = [
      session.select!("model", "second"),
      session.select!("effort", "high", "second"),
      session.select!("effort", "deep", "second"),
    ];
    const first = ["operation_model=edit", "agent-model=second", "second-level=deep"];
    expect(await prompt()).toEqual(first);
    await Promise.all(selections);
    await session.select!("model", "third");
    expect(states.filter(s => s.effort).at(-1)?.effort).toEqual({options: [], selected: null});
    await session.select!("effort", "deep", "third");
    expect(await prompt("next")).toEqual([...first, "agent-model=third"]);
  } finally {
    await session.dispose!();
  }
});
