import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type { KernelHostContext, KernelSessionContext } from "@baocode/kernel-sdk";
import genericAcp from "../../plugins/generic-acp/src/index.ts";

const agent = String.raw
`
import {join} from "node:path";
const {other, docs} = process.env;
const send = msg => console.log(JSON.stringify({jsonrpc:"2.0", ...msg}));
const tests = [
  ["fs/write_text_file", {path:join(other,"out"), content:"written"}],
  ["fs/read_text_file", {path:join(other,"out")}],
  ["fs/read_text_file", {path:join(docs,"note")}],
  ["fs/write_text_file", {path:join(docs,"note"), content:"forbidden"}],
  ["fs/write_text_file", {path:join(other,"alias","note"), content:"forbidden"}],
  ["fs/read_text_file", {path:"relative"}],
  ["fs/write_text_file", {path:join(other,"out"),sessionId:"wrong",content:"forbidden"}],
  ["terminal/create", {command:process.execPath, args:["--version"], cwd:docs}],
  ["terminal/create", {command:process.execPath, args:["--version"], cwd:join(other,"alias")}],
  ["terminal/create", {command:process.execPath, args:["-e", "console.log(process.cwd())"], cwd:other}],
];
const replies = [];
let prompt, terminalId;
function next() {
  const [method, params] = tests.shift();
  send({id:"check", method, params:{sessionId:"s", ...params}});
}
for await (const line of console) {
  const {id, method, result, error} = JSON.parse(line);
  if (method === "initialize") send({id,result:{protocolVersion:1,agentCapabilities:{}}});
  else if (method === "session/new") send({id,result:{sessionId:"s"}});
  else if (method === "session/prompt") { prompt = id; next(); }
  else if (id === "check" && tests.length) {
    replies.push(error ? "blocked" : result.content ?? "ok");
    next();
  } else if (id === "check") {
    terminalId = result.terminalId;
    send({id:"wait", method:"terminal/wait_for_exit", params:{sessionId:"s",terminalId}});
  } else if (id === "wait") {
    send({id:"output", method:"terminal/output", params:{sessionId:"s",terminalId}});
  } else if (id === "output") {
    replies.push(result.output.trim());
    send({method:"session/update",params:{sessionId:"s",update:{sessionUpdate:"agent_message_chunk",content:{type:"text",text:JSON.stringify(replies)}}}});
    send({id:prompt,result:{stopReason:"end_turn"}});
  } else if (id != null) send({id,result:{}});
}
`;

test("Generic ACP SSH allows explicit folders, keeping brief directories read-only and blocking symlink escapes", async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "acp-workspace-")));
  const cwd = join(root, "project");
  const other = join(root, "second project");
  const docs = join(root, "readable");
  for (const dir of [cwd, other, docs]) mkdirSync(dir);
  writeFileSync(join(docs, "note"), "reference");
  symlinkSync(docs, join(other, "alias"), "dir");
  const edits: string[] = [];
  const messages: string[] = [];
  const emit = createSessionEmitter(event => {
    if (event.type === "textDelta") messages.push(event.text);
  }, () => {});
  const host = {
    config: {}, env: {}, proxyEnv: {}, hostInfo: {isRemote: true, hostName: "dev"}, log() {},
    resolveAcpLaunch: () => ({command: process.execPath, args: ["-e", agent], env: {other, docs}}),
  } as unknown as KernelHostContext;
  const session = await genericAcp.createSession({
    instanceId: "instance", sessionId: "chat", cwd, host, hostInfo: host.hostInfo,
    emit, settings: {}, mcpServers: [], sdkServers: [], workspace: {folders: [other], reaches: [docs]},
    brief: {files: [], skills: [], readable: [docs], directories: [docs]},
    beforeEdit: async path => { edits.push(path); }, afterEdit: async () => {}, emitStream() {},
  } as KernelSessionContext);
  try {
    await session.prepare!(emit);
    await session.send({id: "turn", text: "go"}, emit);
    expect(JSON.parse(messages.join(""))).toEqual([
      "ok", "written", "reference", "blocked", "blocked", "blocked", "blocked", "blocked", "blocked", other,
    ]);
    expect(edits).toEqual([join(other, "out")]);
    expect(readFileSync(join(other, "out"), "utf8")).toBe("written");
  } finally {
    await session.dispose!();
    rmSync(root, {recursive: true, force: true});
  }
});
