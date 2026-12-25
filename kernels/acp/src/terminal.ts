import { existsSync } from "node:fs";
import { isAbsolute } from "node:path";
import process from "node:process";
import type { KernelTask } from "@baocode/kernel-sdk";
import { ACP_INVALID_PARAMS, AcpError } from "./client.ts";

// Keep the escape parser and UTF-8 decoder per stream. OSC and CSI can span
// reads, including the two bytes of the string terminator.
class PlainOutput {
  private state: "text" | "escape" | "csi" | "string" = "text";
  private escaped = false;
  private decoder = new TextDecoder();

  decode(chunk?: Uint8Array): string {
    const text = this.decoder.decode(chunk, { stream: chunk !== undefined });
    if (this.state === "text" && !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/.test(text)) return text;
    let out = "";
    for (const c of text) {
      if (this.state === "string") {
        if (c === "\x07" || c === "\x9c" || (this.escaped && c === "\\")) {
          this.state = "text";
          this.escaped = false;
        } else this.escaped = c === "\x1b";
      } else if (this.state === "escape") {
        this.state = c === "[" ? "csi" : "]PX^_".includes(c) ? "string" : "text";
      } else if (this.state === "csi") {
        if (c >= "@" && c <= "~") this.state = "text";
      } else if (c === "\x1b") this.state = "escape";
      else if (c === "\x9b") this.state = "csi";
      else if ("\x90\x98\x9d\x9e\x9f".includes(c)) this.state = "string";
      else if ((c >= " " && (c < "\x7f" || c > "\x9f")) || "\r\n\t".includes(c)) out += c;
    }
    return out;
  }
}

function validString(value: unknown): value is string {
  return typeof value === "string" && !value.includes("\0");
}

type Exit = { exitCode: number | null; signal: string | null };

export class ManagedTerminal {
  readonly startedAt = Date.now();
  readonly command: string;
  readonly done: Promise<Exit>;
  exitStatus: Exit | null = null;
  truncated = false;
  readonly toolIds = new Set<string>();
  private readonly proc: ReturnType<typeof Bun.spawn>;
  private readonly outputLimit: number;
  private readonly chunks: Buffer[] = [];
  private cachedOutput?: string;
  private bytes = 0;
  private notification?: ReturnType<typeof setTimeout>;
  private stopping?: Promise<void>;

  constructor(
    readonly id: string,
    readonly sessionId: string,
    readonly turnId: string | null,
    params: Record<string, unknown>,
    resolveCwd: (path?: string) => string,
    baseEnv: Record<string, string | undefined>,
    strict: boolean,
    private readonly changed: (term: ManagedTerminal) => void,
  ) {
    const command = params.command;
    const args = params.args ?? [];
    const cwd = params.cwd;
    const limit = params.outputByteLimit ?? (strict ? 1048576 : 262144);
    if (!validString(command) || !command || !Array.isArray(args) || !args.every(validString)) {
      throw new AcpError(ACP_INVALID_PARAMS, "Invalid terminal command or arguments");
    }
    if (cwd != null && (!validString(cwd) || !cwd || (strict && !isAbsolute(cwd)))) {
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
    // Older non-generic plugins also send shell command lines without args.
    let argv = [command, ...args];
    if (!strict && params.args === undefined && /[\s|&;<>()$`"']/.test(command) && !existsSync(command)) {
      argv = process.platform === "win32" ? ["cmd.exe", "/c", command] : ["/bin/sh", "-c", command];
    }
    const proc = Bun.spawn(argv, {
      cwd: resolveCwd(cwd ?? undefined), env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
      windowsHide: true, detached: process.platform !== "win32",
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

  private async pump(stream: ReadableStream<Uint8Array>): Promise<void> {
    const plain = new PlainOutput();
    const reader = stream.getReader();
    try {
      for (;;) {
        const { done, value } = await reader.read();
        const text = plain.decode(value);
        if (text) this.append(Buffer.from(text));
        if (done) break;
      }
    } finally {
      reader.releaseLock();
    }
  }

  private append(chunk: Buffer): void {
    this.cachedOutput = undefined;
    this.chunks.push(chunk);
    this.bytes += chunk.length;
    while (this.bytes > this.outputLimit) {
      this.truncated = true;
      const first = this.chunks[0];
      let skip = this.bytes - this.outputLimit;
      while (skip < first.length && (first[skip] & 0xc0) === 0x80) skip++;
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

  get output(): string {
    return this.cachedOutput ??= Buffer.concat(this.chunks, this.bytes).toString();
  }

  get itemId(): string {
    return "acp_terminal_item_" + this.id;
  }

  get status(): KernelTask["status"] {
    return !this.exitStatus ? "running" : this.exitStatus.exitCode === 0 ? "succeeded" : "failed";
  }

  get task(): KernelTask {
    return {
      id: this.id, kind: "command", description: this.command,
      background: true, stoppable: !this.exitStatus, startedAt: this.startedAt,
      toolUseId: this.toolIds.values().next().value ?? this.itemId,
      summary: this.output, status: this.status,
    };
  }

  stop(): Promise<void> {
    return this.stopping ??= this.terminate().catch((error) => {
      this.stopping = undefined;
      throw error;
    });
  }

  private signal(signal: "SIGTERM" | "SIGKILL"): void {
    if (this.exitStatus) return;
    if (process.platform === "win32") {
      this.proc.kill(signal);
      return;
    }
    // POSIX detached spawn gives this command its own group. Descendants can
    // otherwise keep the output pipes open after the shell has exited.
    try {
      process.kill(-this.proc.pid, signal);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
    }
  }

  private async terminate(): Promise<void> {
    if (this.exitStatus) return;
    this.signal("SIGTERM");
    let force: ReturnType<typeof setTimeout> | undefined;
    let deadline: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([
        this.done,
        new Promise<never>((_, reject) => {
          force = setTimeout(() => {
            try {
              this.signal("SIGKILL");
            } catch (error) {
              reject(error);
            }
          }, 2000);
          deadline = setTimeout(() => reject(new Error("Terminal did not exit")), 7000);
        }),
      ]);
    } finally {
      clearTimeout(force);
      clearTimeout(deadline);
    }
  }
}
