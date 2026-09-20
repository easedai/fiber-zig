// Issue #435: generate session-log corpus fixtures and measure durable-write cost.
import { execFileSync, spawn as nodeSpawn } from "node:child_process";
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { FIBER_BIN, REPO_ROOT, runFx } from "./eval-helpers";
import {
  codexFinalText,
  codexReasoning,
  codexSerializedToolCall,
  FAKE_CODEX_DEFAULT_MODEL,
  seededFakeCodexEnv,
  startFakeCodex,
} from "./tmux-helpers";

const SEED = 435;
const GENERATE_TOOL_STEPS = 9;
const TURN_TIMEOUT_MS = 600_000;
const DEFAULT_TURNS = [1, 9, 31, 63, 120];
const DEFAULT_TOOL_CALLS = [9, 159, 429];
const P50 = {
  prompt: 93,
  assistant: 550,
  args: 228,
  result: 1307,
  reasoning: 1574,
  signature: 1574,
} as const;
const P90 = {
  prompt: 2269,
  assistant: 1388,
  args: 1316,
  result: 5694,
  reasoning: 5850,
  signature: 5900,
} as const;

type MixSize = typeof P50;
type FakeCodex = ReturnType<typeof startFakeCodex>;
type Cell = {
  turns: number;
  tool_calls: number;
  fsyncs: number;
  fsyncs_by_site: Record<string, number>;
  state_rewrite_bytes: number;
  fsync_ns: number;
  log_growth_by_kind: Record<string, number>;
  turn_ms: number;
  resume_ms: number;
  rss_bytes: number;
};

function usage(): never {
  console.error("usage: bun storage-bench.ts generate [--turns 1,9,31,63,120] [--out dir]");
  console.error(
    "       bun storage-bench.ts measure --corpus <dir> [--turns csv] [--tool-calls csv] [--out file.json]",
  );
  process.exit(1);
}

function fill(kind: string, n: number): string {
  const stamp = `${kind}:${SEED}:`;
  if (stamp.length >= n) return stamp.slice(0, n);
  const chunk = "abcdefghijklmnopqrstuvwxyz0123456789";
  const rest = n - stamp.length;
  return stamp + chunk.repeat(Math.ceil(rest / chunk.length)).slice(0, rest);
}

function payloadFile(n: number): string {
  const line = "x".repeat(80) + "\n";
  return line.repeat(Math.ceil(n / line.length)).slice(0, n);
}

function paddedArgs(path: string, size: number): string {
  const head = `{"path":${JSON.stringify(path)},"pad":"`;
  const tail = `"}`;
  const pad = size - head.length - tail.length;
  if (pad < 0) throw new Error(`path ${path} too long for ${size}-byte args`);
  return head + "x".repeat(pad) + tail;
}

function p90(index: number): boolean {
  return index % 5 === 4;
}

function mixSize(index: number): MixSize {
  return p90(index) ? P90 : P50;
}

function writePayloads(workspace: string): void {
  writeFileSync(join(workspace, "payload-p50.txt"), payloadFile(P50.result));
  writeFileSync(join(workspace, "payload-p90.txt"), payloadFile(P90.result));
}

// Two-tier p50/p90 mix shared by generate and measure. `served` is 1-based
// within the turn; the first `toolSteps` bodies are read_file calls, then one
// final assistant text.
function fakeCodexTurnBody(served: number, turnIndex: number, toolSteps: number): string {
  const size = mixSize(served - 1);
  const reasoning = codexReasoning(
    fill("reason", size.reasoning),
    `rs_${turnIndex}_${served}`,
    size.signature,
  );
  if (served > toolSteps) {
    return reasoning + codexFinalText(fill("assistant", size.assistant));
  }
  const path = p90(served - 1) ? "payload-p90.txt" : "payload-p50.txt";
  return reasoning + codexSerializedToolCall(
    `call_${turnIndex}_${served}`,
    "read_file",
    paddedArgs(path, size.args),
    fill("assistant", size.assistant),
  );
}

function dirBytes(path: string): number {
  let total = 0;
  for (const entry of readdirSync(path, { withFileTypes: true })) {
    const child = join(path, entry.name);
    total += entry.isDirectory() ? dirBytes(child) : statSync(child).size;
  }
  return total;
}

function modeOctal(path: string): string {
  return (statSync(path).mode & 0o777).toString(8).padStart(4, "0");
}

// Tar filters, cp implementations, and umask differ across platforms; loose modes
// from extract/copy would make fiber reject session state (PrivateStatePermissionsUnsupported).
function enforcePrivateSessionStatePermissions(root: string): void {
  const walk = (path: string): void => {
    const st = statSync(path);
    if (st.isDirectory()) {
      chmodSync(path, 0o700);
      for (const entry of readdirSync(path, { withFileTypes: true })) {
        walk(join(path, entry.name));
      }
      return;
    }
    if (st.isFile()) chmodSync(path, 0o600);
  };
  walk(root);
}

function parseSessionId(stdout: string): string {
  const parsed = JSON.parse(stdout.trim()) as { data?: { session_id?: unknown } };
  const id = parsed.data?.session_id;
  if (typeof id !== "string" || id.length === 0) {
    throw new Error(`no session_id in JSON: ${stdout.slice(0, 500)}`);
  }
  return id;
}

function parsePositiveCsv(value: string, flag: string): number[] {
  const nums = value.split(",").map((part) => Number(part.trim()));
  if (nums.length === 0 || nums.some((n) => !Number.isSafeInteger(n) || n < 1)) {
    throw new Error(`invalid ${flag}: ${value}`);
  }
  return nums;
}

function discoverTurns(corpus: string): number[] {
  const turns: number[] = [];
  for (const name of readdirSync(corpus)) {
    const match = /^turns-(\d+)$/.exec(name);
    if (!match) continue;
    if (!statSync(join(corpus, name)).isDirectory()) continue;
    turns.push(Number(match[1]));
  }
  turns.sort((a, b) => a - b);
  if (turns.length === 0) throw new Error(`no turns-* fixtures in ${corpus}`);
  return turns;
}

function parseArgs(argv: string[]) {
  const mode = argv[0];
  if (mode === "generate") {
    let turns = DEFAULT_TURNS;
    let out = join(REPO_ROOT, "benchmarks/corpus/raw");
    for (let i = 1; i < argv.length; i++) {
      const flag = argv[i];
      const value = argv[i + 1];
      if (flag === "--turns" && value) {
        turns = parsePositiveCsv(value, "--turns");
        i++;
      } else if (flag === "--out" && value) {
        out = resolve(value);
        i++;
      } else {
        usage();
      }
    }
    return { mode, turns, out } as const;
  }
  if (mode === "measure") {
    let corpus = "";
    let turns: number[] | undefined;
    let toolCalls = DEFAULT_TOOL_CALLS;
    let out = join(REPO_ROOT, "benchmarks/results/storage.json");
    for (let i = 1; i < argv.length; i++) {
      const flag = argv[i];
      const value = argv[i + 1];
      if (flag === "--corpus" && value) {
        corpus = resolve(value);
        i++;
      } else if (flag === "--turns" && value) {
        turns = parsePositiveCsv(value, "--turns");
        i++;
      } else if (flag === "--tool-calls" && value) {
        toolCalls = parsePositiveCsv(value, "--tool-calls");
        i++;
      } else if (flag === "--out" && value) {
        out = resolve(value);
        i++;
      } else {
        usage();
      }
    }
    if (!corpus) usage();
    return { mode, corpus, turns, toolCalls, out } as const;
  }
  usage();
}

function gitCommit(): string {
  return execFileSync("git", ["-C", REPO_ROOT, "rev-parse", "HEAD"], {
    encoding: "utf8",
  }).trim();
}

function parseLogGrowthByKind(path: string): Record<string, number> {
  const map: Record<string, number> = {};
  const raw = readFileSync(path);
  let start = 0;
  for (let i = 0; i <= raw.length; i++) {
    if (i < raw.length && raw[i] !== 10) continue;
    if (i === start) {
      start = i + 1;
      continue;
    }
    const line = raw.subarray(start, i);
    const kind = (JSON.parse(line.toString("utf8")) as { kind?: unknown }).kind;
    if (typeof kind === "string") {
      map[kind] = (map[kind] ?? 0) + (i - start + (i < raw.length ? 1 : 0));
    }
    start = i + 1;
  }
  return map;
}

function subtractCounts(
  after: Record<string, number>,
  before: Record<string, number>,
): Record<string, number> {
  const out: Record<string, number> = {};
  for (const [kind, bytes] of Object.entries(after)) {
    const delta = bytes - (before[kind] ?? 0);
    if (delta !== 0) out[kind] = delta;
  }
  return out;
}

function parseDurable(stderr: string): {
  fsyncs: number;
  fsyncs_by_site: Record<string, number>;
  state_rewrite_bytes: number;
  fsync_ns: number;
} {
  let fsyncs = 0;
  const fsyncs_by_site: Record<string, number> = {};
  let state_rewrite_bytes = 0;
  let fsync_ns = 0;
  for (const line of stderr.split("\n")) {
    if (!line.startsWith("fiber-durable ")) continue;
    const fields: Record<string, string> = {};
    for (const part of line.slice("fiber-durable ".length).trim().split(/\s+/)) {
      const eq = part.indexOf("=");
      if (eq < 0) continue;
      fields[part.slice(0, eq)] = part.slice(eq + 1);
    }
    if (fields.kind === "file" || fields.kind === "dir") {
      fsyncs += 1;
      const site = fields.at ?? "";
      fsyncs_by_site[site] = (fsyncs_by_site[site] ?? 0) + 1;
      fsync_ns += Number(fields.ns ?? 0);
    } else if (fields.kind === "replace") {
      // Durable-replace payload bytes only (`kind=replace ... bytes=`). Log appends
      // are fsynced too but excluded here; their bytes appear in log_growth_by_kind.
      state_rewrite_bytes += Number(fields.bytes ?? 0);
    }
  }
  return { fsyncs, fsyncs_by_site, state_rewrite_bytes, fsync_ns };
}

// Sampled peak via `ps -o rss=` every 50ms. A spike between samples can be
// missed — accepted limit, not a bug to engineer around. `ps` reports KiB on
// both macOS and Linux; convert to bytes.
function rssBytes(pid: number): number {
  try {
    const out = execFileSync("ps", ["-o", "rss=", "-p", String(pid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    const kib = Number(out);
    if (!Number.isFinite(kib) || kib <= 0) return 0;
    return Math.round(kib * 1024);
  } catch {
    return 0;
  }
}

function watchFirstRequest(codex: FakeCodex, onFirst: () => void): void {
  let fired = false;
  const note = () => {
    if (fired) return;
    fired = true;
    onFirst();
  };
  for (const bag of [codex.requests, codex.modelRequests, codex.tokenRequests]) {
    const inner = bag.push.bind(bag);
    bag.push = ((...items: typeof bag extends Array<infer T> ? T[] : never[]) => {
      note();
      return inner(...items);
    }) as typeof bag.push;
  }
}

function fiberEnv(extra: Record<string, string | undefined>): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...process.env, NO_COLOR: "1" };
  for (const [key, value] of Object.entries(extra)) {
    if (value === undefined) delete env[key];
    else env[key] = value;
  }
  return env;
}

async function runMeasuredAsk(opts: {
  args: string[];
  cwd: string;
  env: Record<string, string | undefined>;
  codex: FakeCodex;
  statePaths?: { sessionDir: string; eventsPath: string };
}): Promise<{ turn_ms: number; resume_ms: number; rss_bytes: number; stdout: string; stderr: string }> {
  if (!existsSync(FIBER_BIN)) {
    throw new Error(`fiber binary not found at ${FIBER_BIN}. Run 'zig build' first.`);
  }

  // resume_ms is spawn → first HTTP request at fake Codex (startup + session
  // load). It does not isolate the log read.
  let firstRequestAt: number | undefined;
  watchFirstRequest(opts.codex, () => {
    firstRequestAt = performance.now();
  });

  const spawnedAt = performance.now();
  const child = nodeSpawn(FIBER_BIN, opts.args, {
    env: fiberEnv(opts.env),
    cwd: opts.cwd,
    stdio: ["pipe", "pipe", "pipe"],
  });
  const stdoutBufs: Buffer[] = [];
  const stderrBufs: Buffer[] = [];
  child.stdout.on("data", (d: Buffer) => stdoutBufs.push(d));
  child.stderr.on("data", (d: Buffer) => stderrBufs.push(d));
  child.stdin.end();

  let peakRss = 0;
  const sample = () => {
    if (child.pid == null) return;
    const bytes = rssBytes(child.pid);
    if (bytes > peakRss) peakRss = bytes;
  };
  sample();
  const rssTimer = setInterval(sample, 50);

  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    child.kill("SIGKILL");
  }, TURN_TIMEOUT_MS);

  const { code, signal } = await new Promise<{
    code: number | null;
    signal: NodeJS.Signals | null;
  }>((resolveClose) => {
    child.on("close", (exitCode, exitSignal) => {
      resolveClose({ code: exitCode, signal: exitSignal });
    });
  });
  clearTimeout(timer);
  clearInterval(rssTimer);
  sample();

  const stdout = Buffer.concat(stdoutBufs).toString();
  const stderr = Buffer.concat(stderrBufs).toString();
  const turn_ms = Math.round(performance.now() - spawnedAt);
  if (timedOut || code !== 0) {
    let perm = "";
    if (opts.statePaths) {
      const { sessionDir, eventsPath } = opts.statePaths;
      const sessionMode = existsSync(sessionDir) ? modeOctal(sessionDir) : "missing";
      const eventsMode = existsSync(eventsPath) ? modeOctal(eventsPath) : "missing";
      perm = `\nsession_dir mode=${sessionMode} events.jsonl mode=${eventsMode}`;
    }
    throw new Error(
      `fiber ask failed code=${code} signal=${signal} timedOut=${timedOut}${perm}\nstdout: ${stdout.slice(0, 800)}\nstderr: ${stderr.slice(0, 1500)}`,
    );
  }
  if (firstRequestAt === undefined) {
    throw new Error("fiber ask produced no request at fake Codex");
  }
  return {
    turn_ms,
    resume_ms: Math.round(firstRequestAt - spawnedAt),
    rss_bytes: peakRss,
    stdout,
    stderr,
  };
}

function sumCounts(map: Record<string, number>): number {
  let total = 0;
  for (const n of Object.values(map)) total += n;
  return total;
}

function printCell(cell: Cell): void {
  const rssMib = cell.rss_bytes / (1024 * 1024);
  console.log(
    `${cell.turns}\t${cell.tool_calls}\t${cell.fsyncs}\t${cell.state_rewrite_bytes}\t${sumCounts(cell.log_growth_by_kind)}\t${cell.turn_ms}\t${cell.resume_ms}\t${rssMib.toFixed(1)}`,
  );
}

async function generateTurnFixture(turns: number, outDir: string): Promise<string> {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fiber-storage-bench-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fiber"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fiber", "settings.json"), "{}");
  writePayloads(workspace);

  let served = 0;
  let turnIndex = 0;
  const codex = startFakeCodex({
    route: () => fakeCodexTurnBody(++served, turnIndex, GENERATE_TOOL_STEPS),
  });

  const stderrChunks: string[] = [];
  let sessionId = "";
  const started = performance.now();
  try {
    for (let turn = 1; turn <= turns; turn++) {
      served = 0;
      turnIndex = turn;
      const prompt = fill("prompt", mixSize(turn - 1).prompt);
      const args = ["ask", "--permission-mode", "auto", "--json"];
      if (sessionId) args.push("--resume-id", sessionId);
      args.push(prompt);
      const result = await runFx(args, {
        cwd: workspace,
        env: seededFakeCodexEnv(home, codex, {
          FIBER_MODEL: FAKE_CODEX_DEFAULT_MODEL,
          FIBER_STATE_DIR: undefined,
        }),
        timeoutMs: TURN_TIMEOUT_MS,
      });
      if (result.stderr) stderrChunks.push(result.stderr);
      if (result.code !== 0 || result.timedOut) {
        throw new Error(
          `fiber ask turn ${turn} failed code=${result.code} timedOut=${result.timedOut}\nstdout: ${result.stdout.slice(0, 800)}\nstderr: ${result.stderr.slice(0, 1500)}`,
        );
      }
      if (!sessionId) sessionId = parseSessionId(result.stdout);
    }
  } finally {
    codex.stop();
  }
  const wallS = (performance.now() - started) / 1000;

  const sessionDir = join(home, ".fiber", "sessions", sessionId);
  const dest = join(outDir, `turns-${turns}`);
  rmSync(dest, { recursive: true, force: true });
  mkdirSync(outDir, { recursive: true });
  cpSync(sessionDir, dest, { recursive: true });

  const eventsBytes = statSync(join(dest, "events.jsonl")).size;
  const totalBytes = dirBytes(dest);
  console.log(
    `turns=${turns} tool_calls=${turns * GENERATE_TOOL_STEPS} wall=${wallS.toFixed(1)}s events=${eventsBytes} dir=${totalBytes}`,
  );
  return stderrChunks.join("");
}

async function measureCell(corpus: string, turns: number, toolCalls: number): Promise<Cell> {
  const fixture = join(corpus, `turns-${turns}`);
  const sessionMeta = JSON.parse(readFileSync(join(fixture, "session.json"), "utf8")) as {
    id?: unknown;
  };
  if (typeof sessionMeta.id !== "string" || sessionMeta.id.length === 0) {
    throw new Error(`no session id in ${fixture}/session.json`);
  }
  const sessionId = sessionMeta.id;

  const root = realpathSync(mkdtempSync(join(tmpdir(), "fiber-storage-bench-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const sessionDir = join(home, ".fiber", "sessions", sessionId);
  mkdirSync(join(home, ".fiber", "sessions"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fiber", "settings.json"), "{}");
  writePayloads(workspace);
  cpSync(fixture, sessionDir, { recursive: true });
  enforcePrivateSessionStatePermissions(home);

  const logPath = join(sessionDir, "events.jsonl");
  const logBefore = parseLogGrowthByKind(logPath);

  let served = 0;
  const turnIndex = turns + 1;
  const codex = startFakeCodex({
    route: () => fakeCodexTurnBody(++served, turnIndex, toolCalls),
  });
  try {
    const prompt = fill("prompt", mixSize(turns).prompt);
    const run = await runMeasuredAsk({
      args: ["ask", "--permission-mode", "auto", "--json", "--resume-id", sessionId, prompt],
      cwd: workspace,
      env: seededFakeCodexEnv(home, codex, {
        FIBER_MODEL: FAKE_CODEX_DEFAULT_MODEL,
        FIBER_STATE_DIR: undefined,
        FIBER_TRACE_DURABLE: "1",
      }),
      codex,
      statePaths: { sessionDir, eventsPath: logPath },
    });
    const durable = parseDurable(run.stderr);
    const log_growth_by_kind = subtractCounts(parseLogGrowthByKind(logPath), logBefore);
    return {
      turns,
      tool_calls: toolCalls,
      ...durable,
      log_growth_by_kind,
      turn_ms: run.turn_ms,
      resume_ms: run.resume_ms,
      rss_bytes: run.rss_bytes,
    };
  } finally {
    codex.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

async function generate(turns: number[], out: string): Promise<void> {
  const stderr: string[] = [];
  for (const n of turns) stderr.push(await generateTurnFixture(n, out));
  const combined = stderr.join("");
  if (combined) process.stderr.write(combined);
}

async function measure(args: {
  corpus: string;
  turns: number[] | undefined;
  toolCalls: number[];
  out: string;
}): Promise<void> {
  if (!existsSync(args.corpus) || !statSync(args.corpus).isDirectory()) {
    throw new Error(`corpus is not a directory: ${args.corpus}`);
  }
  const turns = args.turns ?? discoverTurns(args.corpus);
  for (const turnCount of turns) {
    const fixture = join(args.corpus, `turns-${turnCount}`);
    if (!existsSync(join(fixture, "session.json"))) {
      throw new Error(`missing turns-${turnCount} fixture ${fixture}`);
    }
  }

  console.log(
    "turns\ttool_calls\tfsyncs\tstate_rewrite_bytes\tlog_growth_bytes\tturn_ms\tresume_ms\trss_mib",
  );
  const cells: Cell[] = [];
  for (const turnCount of turns) {
    for (const toolCalls of args.toolCalls) {
      const cell = await measureCell(args.corpus, turnCount, toolCalls);
      cells.push(cell);
      printCell(cell);
    }
  }

  mkdirSync(dirname(args.out), { recursive: true });
  writeFileSync(
    args.out,
    `${JSON.stringify(
      {
        platform: process.platform,
        arch: process.arch,
        commit: gitCommit(),
        cells,
      },
      null,
      2,
    )}\n`,
  );
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.mode === "generate") {
    await generate(args.turns, args.out);
    return;
  }
  await measure(args);
}

await main();
