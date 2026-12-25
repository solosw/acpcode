import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createSessionEmitter } from "@baocode/kernel-sdk";
import type { ForeignBrief, KernelCommand, KernelHostContext } from "@baocode/kernel-sdk";
import generic from "../../plugins/generic-acp/src/index.ts";
import { agentBrief, mergeCommands, promptBlocks, systemPrompt } from "../src/prompt.ts";

let root: string;
beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "generic-acp-prompt-"));
  mkdirSync(join(root, "project"));
  mkdirSync(join(root, "rules", "nested"), { recursive: true });
  writeFileSync(join(root, "rules", "nested", "a.md"), "Follow agent rules");
  for (const [name, config] of [["local", "argument-hint: files"], ["disabled", ""],
    ["private", "disable-model-invocation: true"], ["hidden", "user-invocable: false"]]) {
    const dir = join(root, "skills", name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "SKILL.md"),
      "---\nname: " + name + "\ndescription: Test skill\n" + config + "\n---\nDo $1 then $ARGUMENTS[1] in \u0024{CLAUDE_SKILL_DIR}");
  }
});
afterEach(() => rmSync(root, { recursive: true, force: true }));

const base: ForeignBrief = { files: [], skills: [], instructions: "Project instruction" };
const switches = { "claudeCode.disabledSkills": ["disabled"] };
function spec() {
  return { command: process.execPath, args: [], skillsDirectory: join(root, "skills"), rulesDirectory: join(root, "rules") };
}

test("configured directories add enabled slash commands and scoped rules without following symlinks", () => {
  writeFileSync(join(root, "rules", "conditional.md"), "---\npaths: ['*.dart']\n---\nScoped body");
  writeFileSync(join(root, "outside.md"), "Outside");
  if (process.platform !== "win32") {
    symlinkSync(join(root, "outside.md"), join(root, "rules", "link.md"));
    symlinkSync(join(root, "skills", "disabled"), join(root, "skills", "alias"));
  }
  const brief = agentBrief(base, spec(), switches)!;
  expect(brief.files).toHaveLength(2);
  expect(brief.files[0].text).toContain("*.dart");
  expect(brief.files[0].text).not.toContain("Scoped body");
  expect(brief.skills.map((s) => s.name)).toEqual(["hidden", "local"]);
  expect(brief.commands?.map((c) => c.name)).toEqual(["local", "private"]);
  expect(mergeCommands([{ name: "local", description: "Native" }], brief)[0].description).toBe("Native");
  expect(promptBlocks("/local hi", [{ name: "local" }], brief, {}, "s", () => "never"))
    .toEqual([{ type: "text", text: "/local hi" }]);
  expect(agentBrief({ ...base, ownPrompt: true }, spec(), switches)?.files).toHaveLength(0);
});

test("own prompts omit skills and defaults, overrides require advertised support", () => {
  const warnings: string[] = [];
  const warn = (s: string) => warnings.push(s);
  const brief = { ...base, coreOverride: "Replace", text: "Extra", ownPrompt: true };
  expect(systemPrompt(brief, { session: { systemPrompt: { mode: { override: {} } } } }, warn))
    .toEqual({ mode: "override", content: [{ type: "text", text: base.instructions }] });
  expect(systemPrompt(brief, { sessionCapabilities: { systemPrompt: true } }, warn)?.mode).toBe("append");
  expect(systemPrompt(brief, {}, warn)).toBeUndefined();
  expect(systemPrompt({ ...brief, ownPrompt: false }, { session: { systemPrompt: true } }, warn)?.content[0].text)
    .not.toContain("Replace");
  expect(warnings).toHaveLength(3);
});

for (const resume of [false, true]) {
  test("Generic ACP sends a single negotiated prompt and merges slash commands on " + (resume ? "load" : "new"), async () => {
    const log = join(root, "log");
    const script = `
      import { appendFileSync } from "node:fs";
      const send = data => console.log(JSON.stringify({jsonrpc:"2.0", ...data}));
      for await (const line of console) {
        const { method, id, params } = JSON.parse(line);
        appendFileSync(${JSON.stringify(log)}, line+"\\n");
        if (method === "initialize") send({id, result:{protocolVersion:1, agentCapabilities:{
          loadSession:true, session:{systemPrompt:true, prompt:{skill:{inline:true}}}
        }}});
        else if (method === "session/new" || method === "session/load") {
          send({method:"session/update",params:{sessionId:"s",update:{sessionUpdate:"available_commands_update",
            availableCommands:[{name:"/native",type:"skill",input:{hint:"path"}}]}}});
          send({id,result:{sessionId:"s"}});
        } else if (method === "session/prompt") send({id,result:{stopReason:"end_turn"}});
        else if (id != null) send({id,result:{}});
      }
    `;
    const host = {
      config: {}, env: {}, proxyEnv: {}, hostInfo: { isRemote: false }, log() {},
      async resolveAcpLaunch() { return { ...spec(), args: ["-e", script] }; },
    } as KernelHostContext;
    const cwd = join(root, "project");
    let commands: KernelCommand[] = [];
    const emit = createSessionEmitter(() => {}, patch => { if (patch.commands) commands = patch.commands; });
    const session = await generic.createSession({
      instanceId: "skills", cwd, host, hostInfo: host.hostInfo,
      ...(resume ? { resume: { id: "s", cwd, title: "test", updatedAt: 1 } } : {}),
      brief: { ...base, coreAppend: "Extra instruction" }, switches,
      emit, settings: {}, mcpServers: [], sdkServers: [], emitStream() {},
      async beforeEdit() {}, async afterEdit() {},
    });
    try {
      await session.prepare!(emit);
      await session.send({ id: "t1", text: '/local "my file" x' }, emit);
      await session.send({ id: "t2", text: "/native use /native" }, emit);
      expect(commands.map((c) => c.name)).toEqual(["native", "local", "private"]);
      expect(commands[1].argumentHint).toBe("files");
      expect(commands[1].filePath).toEndWith("SKILL.md");
      const requests = readFileSync(log, "utf8").trim().split("\n").map((s) => JSON.parse(s));
      const init = requests.find((r) => r.method === "initialize");
      expect(init.params.clientCapabilities.session.commands.skill).toEqual({});
      const opened = requests.find((r) => r.method === (resume ? "session/load" : "session/new"));
      expect(opened.params.systemPrompt.mode).toBe("append");
      const text = opened.params.systemPrompt.content[0].text;
      expect(text).toContain("Extra instruction");
      expect(text).toContain("Project instruction");
      expect(text).toContain("Follow agent rules");
      expect(text).not.toContain("- private: Test skill");
      const prompts = requests.filter((r) => r.method === "session/prompt").map((r) => r.params.prompt);
      expect(prompts[0]).toHaveLength(1);
      expect(prompts[0][0].text).toContain("Do my file then x in ");
      expect(prompts[0][0].text).not.toContain("Project instruction");
      expect(prompts[1]).toEqual([{ type: "skill", name: "native" }, { type: "text", text: "use " }, { type: "skill", name: "native" }]);
    } finally {
      await session.dispose!();
    }
  });
}
