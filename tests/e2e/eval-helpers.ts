// Shared helpers for the e2e suites. Requires a built binary; live suites
// additionally need real Codex credentials (see HAS_API_KEY below).
import { execFileSync, spawn as nodeSpawn } from "node:child_process";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

export const FIBER_BIN = resolve(import.meta.dirname, "../../zig-out/bin/fiber");
export const REPO_ROOT = resolve(import.meta.dirname, "../..");

function loadDotEnv(): Record<string, string> {
  const candidates = [join(REPO_ROOT, ".env"), join(REPO_ROOT, ".env.local")];
  const vars: Record<string, string> = {};
  for (const file of candidates) {
    if (!existsSync(file)) continue;
    const lines = readFileSync(file, "utf-8").split("\n");
    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#")) continue;
      const eq = trimmed.indexOf("=");
      if (eq < 0) continue;
      const key = trimmed.slice(0, eq).trim();
      let value = trimmed.slice(eq + 1).trim();
      if (
        (value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'"))
      ) {
        value = value.slice(1, -1);
      }
      vars[key] = value;
    }
  }
  return vars;
}

export function shouldLoadDotEnv(
  environment: NodeJS.ProcessEnv = process.env,
): boolean {
  return environment.FIBER_E2E_DISABLE_DOTENV !== "1";
}

const dotEnvVars = shouldLoadDotEnv() ? loadDotEnv() : {};

for (const [k, v] of Object.entries(dotEnvVars)) {
  if (!process.env[k]) process.env[k] = v;
}

const TEST_HOME_PREFIX = "fiber-test-home-";

export function createIsolatedTestHome(): string {
  return mkdtempSync(join(tmpdir(), TEST_HOME_PREFIX));
}

export function cleanupIsolatedTestHome(home: string): void {
  rmSync(home, { recursive: true, force: true });
}

// Generic fx CLI runner for deterministic command coverage.

export type FxSettledOn = "close" | "drain-grace" | "error" | "unreaped";

export interface FxRunResult {
  stdout: string;
  stderr: string;
  code: number | null;
  signal: NodeJS.Signals | null;
  timedOut: boolean;
  killSent: boolean;
  elapsedMs: number;
  pid: number | null;
  processStateAtTimeout: string;
  processStateAfterClose: string;
  stdioDrainIncomplete: boolean;
  settledOn: FxSettledOn;
  survivingGroupPids: number[];
}

function captureFxProcessState(): string {
  try {
    return execFileSync("ps", ["-axo", "pid,ppid,stat,etime,command"], {
      encoding: "utf8",
    }).split("\n").filter((line) =>
      line.includes("/zig-out/bin/fiber") ||
      line.includes("mcp-modern-") ||
      line.includes("mcp-legacy-") ||
      line.includes("bun test")
    ).join("\n");
  } catch {
    return "process snapshot unavailable";
  }
}

function listProcessGroupPids(pgid: number): number[] {
  try {
    const out = execFileSync("ps", ["-axo", "pid=,pgid="], { encoding: "utf8" });
    const pids: number[] = [];
    for (const line of out.split("\n")) {
      const parts = line.trim().split(/\s+/);
      if (parts.length < 2) continue;
      const pid = Number(parts[0]);
      const group = Number(parts[1]);
      if (group === pgid && Number.isSafeInteger(pid) && pid > 0) {
        pids.push(pid);
      }
    }
    return pids;
  } catch {
    return [];
  }
}

export async function runFx(
  args: string[],
  opts: {
    cwd?: string;
    env?: Record<string, string | undefined>;
    stdin?: string | Uint8Array;
    timeoutMs?: number;
    allowIncompleteStdioDrain?: boolean;
  } = {},
): Promise<FxRunResult> {
  if (!existsSync(FIBER_BIN)) {
    throw new Error(`fiber binary not found at ${FIBER_BIN}. Run 'zig build' first.`);
  }

  const { cwd, timeoutMs = 15_000 } = opts;
  const stdioDrainGraceMs = 2_000;

  const result = await new Promise<FxRunResult>((resolvePromise) => {
    const env: Record<string, string | undefined> = {
      ...dotEnvVars,
      ...process.env,
      NO_COLOR: "1",
      HOME: process.env.HOME ?? "",
      PATH: process.env.PATH ?? "",
    };
    for (const [key, value] of Object.entries(opts.env ?? {})) {
      if (value === undefined) {
        delete env[key];
      } else {
        env[key] = value;
      }
    }

    // `detached` puts the child in its own process group so a timeout can
    // SIGKILL grandchildren that inherited stdout/stderr. Without that, Node
    // never emits `close` (pipes stay open) and the timeout cannot rescue
    // the wait, because the wait is the `close` event. `unref()` only drops
    // the ChildProcess from the event-loop refcount; it does not orphan the
    // OS process. A successful run stays referenced so the loop waits for
    // `close`. The error, drain-grace, and unreaped paths `unref()` after
    // they settle without waiting for `close`.
    const child = nodeSpawn(FIBER_BIN, args, {
      env,
      cwd: cwd ?? REPO_ROOT,
      stdio: ["pipe", "pipe", "pipe"],
      detached: true,
    });

    const stdoutBufs: Buffer[] = [];
    const stderrBufs: Buffer[] = [];
    const startedAtMs = performance.now();
    let settled = false;
    let timedOut = false;
    let killSent = false;
    let processStateAtTimeout = "";
    let stdioDrainIncomplete = false;
    let survivingGroupPids: number[] = [];
    let timer: ReturnType<typeof setTimeout> | undefined;
    let drainTimer: ReturnType<typeof setTimeout> | undefined;
    let unreapedTimer: ReturnType<typeof setTimeout> | undefined;

    const settle = (
      code: number | null,
      signal: NodeJS.Signals | null,
      settledOn: FxSettledOn,
    ) => {
      if (settled) return;
      settled = true;
      if (timer !== undefined) clearTimeout(timer);
      if (drainTimer !== undefined) clearTimeout(drainTimer);
      if (unreapedTimer !== undefined) clearTimeout(unreapedTimer);
      resolvePromise({
        stdout: Buffer.concat(stdoutBufs).toString(),
        stderr: Buffer.concat(stderrBufs).toString(),
        code,
        signal,
        timedOut,
        killSent,
        elapsedMs: performance.now() - startedAtMs,
        pid: child.pid ?? null,
        processStateAtTimeout,
        processStateAfterClose: code === 0 && !timedOut ? "" : captureFxProcessState(),
        stdioDrainIncomplete,
        settledOn,
        survivingGroupPids,
      });
    };

    const killProcessGroup = (): boolean => {
      const pid = child.pid;
      if (pid !== undefined && pid > 0) {
        try {
          process.kill(-pid, "SIGKILL");
          return true;
        } catch {
          // ESRCH: the group is already gone.
        }
      }
      return child.kill("SIGKILL");
    };

    child.stdout?.on("data", (d: Buffer) => stdoutBufs.push(d));
    child.stderr?.on("data", (d: Buffer) => stderrBufs.push(d));
    child.stdin?.end(opts.stdin);

    timer = setTimeout(() => {
      timedOut = true;
      processStateAtTimeout = captureFxProcessState();
      killSent = killProcessGroup();
      // SIGKILL is not a settle. drain-grace starts only at `exit`, so a
      // wedged direct child (missed kill, D-state, re-parent) would wait
      // forever. This timer settles even if `exit` and `close` never come.
      unreapedTimer = setTimeout(() => {
        if (settled) return;
        const pid = child.pid;
        if (pid !== undefined && pid > 0) {
          survivingGroupPids = listProcessGroupPids(pid);
        }
        child.stdin?.destroy();
        child.stdout?.destroy();
        child.stderr?.destroy();
        child.unref();
        settle(null, null, "unreaped");
      }, stdioDrainGraceMs);
    }, timeoutMs);

    child.on("exit", (code: number | null, signal: NodeJS.Signals | null) => {
      if (settled) return;
      if (unreapedTimer !== undefined) {
        clearTimeout(unreapedTimer);
        unreapedTimer = undefined;
      }
      drainTimer = setTimeout(() => {
        if (settled) return;
        stdioDrainIncomplete = true;
        const pid = child.pid;
        if (pid !== undefined && pid > 0) {
          survivingGroupPids = listProcessGroupPids(pid);
        }
        // Do not SIGKILL the group here. That is the same condition as a
        // leaked stdout-holding descendant: close is late, so this timer
        // fires, and killing would make waitForReapedDescendants see dead
        // pids that fiber never reaped. Destroying our pipe ends unblocks
        // close without reaping the leak.
        child.stdin?.destroy();
        child.stdout?.destroy();
        child.stderr?.destroy();
        child.unref();
        settle(code, signal, "drain-grace");
      }, stdioDrainGraceMs);
    });

    child.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      settle(code, signal, "close");
    });

    child.on("error", (err: Error) => {
      stderrBufs.push(Buffer.from(`${err.message}\n`));
      child.stdin?.destroy();
      child.stdout?.destroy();
      child.stderr?.destroy();
      child.unref();
      settle(null, null, "error");
    });
  });

  if (result.stdioDrainIncomplete && !opts.allowIncompleteStdioDrain) {
    throw new Error(
      `runFx stdio drain incomplete after ${stdioDrainGraceMs}ms ` +
        `(settledOn=${result.settledOn}; pid=${result.pid}; ` +
        `survivingGroupPids=[${result.survivingGroupPids.join(",")}]; ` +
        `code=${result.code}; timedOut=${result.timedOut}). ` +
        `stdout/stderr may be truncated. Pass allowIncompleteStdioDrain: true to inspect the result.`,
    );
  }
  return result;
}

// Live, model-backed suites need real Codex credentials. This used to key off
// a gateway API key, which the Codex-only runtime never sets, so every gated
// suite skipped silently and reported success.
export const HAS_API_KEY: boolean = !!(
  process.env.FIBER_E2E_LIVE ||
  existsSync(join(process.env.HOME ?? "", ".fiber", "chatgpt-auth.json"))
);
