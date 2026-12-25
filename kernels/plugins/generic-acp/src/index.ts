import { createAcpKernel } from "@baocode/kernel-acp";

export default createAcpKernel({
  id: "generic-acp",
  binary: "generic-acp",
  resolveLaunch: (ctx, cwd, _settings, _purpose, instanceId) => {
    if (!ctx.resolveAcpLaunch) {
      throw new Error("Update BaoCode to load configured ACP Agents.");
    }
    return ctx.resolveAcpLaunch(cwd, instanceId);
  },
  capabilities: ["model", "mode", "effort", "permission", "commands", "context", "usage", "watchEdits", "backgroundTasks", "subagents", "loadHistory", "images", "catalog", "mcp", "remote"],
  initClientInfo: { name: "baocode-generic-acp", version: "0.1.0" },
});
