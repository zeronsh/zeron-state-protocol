import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, delimiter, dirname, join } from "node:path";

export const LEFT = new URL("../../build/chrome-left.txt", import.meta.url);
function removeLeft(): void {
  let left: string[];
  try {
    left = readFileSync(LEFT, "utf8").split("\n").filter(Boolean);
  } catch {
    return;
  }
  const still = left.filter((profile) => {
    try {
      rmSync(profile, { recursive: true, force: true });
      return false;
    } catch {
      return true;
    }
  });
  writeFileSync(LEFT, still.map((p) => p + "\n").join(""));
}

const CANDIDATES: Record<string, string[]> = {
  linux: ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser"],
  darwin: ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/Applications/Chromium.app/Contents/MacOS/Chromium"],
  win32: [
    join(process.env.PROGRAMFILES ?? "C:\\Program Files", "Google\\Chrome\\Application\\chrome.exe"),
    join(process.env["PROGRAMFILES(X86)"] ?? "C:\\Program Files (x86)", "Google\\Chrome\\Application\\chrome.exe"),
    join(process.env.LOCALAPPDATA ?? "", "Google\\Chrome\\Application\\chrome.exe"),
  ],
};

export function findChrome(): string | undefined {
  if (process.env.CHROME) return process.env.CHROME;
  for (const c of CANDIDATES[process.platform] ?? []) {
    if (c.includes("/") || c.includes("\\")) {
      if (existsSync(c)) return c;
    } else {
      for (const dir of (process.env.PATH ?? "").split(delimiter)) if (existsSync(join(dir, c))) return join(dir, c);
    }
  }
  return undefined;
}

export interface Page {
  readonly id: string;
  evaluate<T = unknown>(expression: string): Promise<T>;
  quota(bytes?: number): Promise<void>;
  readonly workers: string[];
  preamble(script: string | undefined): Promise<void>;
  cdp<T = any>(method: string, params?: object, session?: string): Promise<T>;
  close(): Promise<void>;
}

async function within(p: Promise<unknown>, ms: number): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<boolean>((done) => (timer = setTimeout(() => done(false), ms)));
  try {
    return await Promise.race([p.then(() => true), late]);
  } finally {
    clearTimeout(timer);
  }
}

function killWhatHolds(profile: string): void {
  if (process.platform !== "win32") {
    const escaped = profile.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    try {
      execFileSync("pkill", ["-KILL", "-f", "--", `--user-data-dir=${escaped}( |$)`], { stdio: "ignore", timeout: 10000 });
    } catch {
    }
    return;
  }
  const name = basename(profile).replace(/'/g, "''");
  const command = `Get-CimInstance Win32_Process -Filter "Name = 'chrome.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains('--user-data-dir=') -and $_.CommandLine.Contains('${name}') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }`;
  try {
    execFileSync("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", command], { stdio: "ignore", timeout: 20000 });
  } catch {
  }
}

export class Chrome {
  #p: ChildProcess;
  #ws: WebSocket;
  #profile: string;
  #next = 0;
  #waiting = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  #sessions = new Map<string, (method: string, params: any) => void>();
  readonly uncaught: string[] = [];

  private constructor(p: ChildProcess, ws: WebSocket, profile: string) {
    this.#p = p;
    this.#ws = ws;
    this.#profile = profile;
    ws.onmessage = (e) => {
      const m = JSON.parse(String(e.data));
      if (m.id !== undefined) {
        const w = this.#waiting.get(m.id);
        this.#waiting.delete(m.id);
        if (m.error) w?.reject(new Error(m.error.message));
        else w?.resolve(m.result);
      } else if (m.sessionId) {
        this.#sessions.get(m.sessionId)?.(m.method, m.params);
      }
    };
    const gone = () => {
      const waiting = [...this.#waiting.values()];
      this.#waiting.clear();
      for (const w of waiting) w.reject(new Error("Chrome has gone"));
    };
    ws.addEventListener("close", gone);
    p.once("exit", gone);
  }

  static async launch(options: { throttled?: boolean; flags?: string[] } = {}): Promise<Chrome> {
    const bin = findChrome();
    if (!bin) throw new Error("no Chrome here: set CHROME to where it is");
    try {
      return await Chrome.#launch(bin, options.flags ?? [], options.throttled === true);
    } catch (e) {
      if (!/sandbox/i.test(String(e))) throw e;
      return await Chrome.#launch(bin, [...(options.flags ?? []), "--no-sandbox"], options.throttled === true);
    }
  }

  static async #launch(bin: string, more: string[], throttled: boolean): Promise<Chrome> {
    removeLeft();
    const profile = mkdtempSync(join(tmpdir(), "zsp-chrome-"));
    const background = ["--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows"];
    const flags = ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--disable-gpu", ...(throttled ? [] : background), ...more];
    const temp = chromeTemp(profile);
    if (temp) mkdirSync(temp);
    const env = temp && { env: { ...process.env, TMPDIR: temp, ...(process.platform === "win32" && { TMP: temp, TEMP: temp }) } };
    const p = spawn(bin, [...flags, "about:blank"], { stdio: ["ignore", "ignore", "pipe"], ...env });
    const url = await new Promise<string>((resolve, reject) => {
      let err = "";
      p.stderr!.on("data", (d) => {
        err += d;
        const m = /DevTools listening on (ws:\/\/\S+)/.exec(err);
        if (m) resolve(m[1]);
      });
      p.on("exit", (code) => {
        letGoOf(profile);
        reject(new Error(`Chrome exited with ${code}: ${err}`));
      });
    });
    const ws = new WebSocket(url);
    await new Promise((resolve, reject) => ((ws.onopen = resolve), (ws.onerror = reject)));
    return new Chrome(p, ws, profile);
  }

  #send<T = any>(method: string, params: object = {}, sessionId?: string): Promise<T> {
    if (this.#ws.readyState !== WebSocket.OPEN) return Promise.reject(new Error("Chrome has gone"));
    const id = ++this.#next;
    this.#ws.send(JSON.stringify({ id, method, params, sessionId }));
    return new Promise((resolve, reject) => this.#waiting.set(id, { resolve, reject }));
  }

  get pid(): number | undefined {
    return this.#p.pid;
  }
  get profile(): string {
    return this.#profile;
  }

  async open(url: string, say: (line: string) => void = console.log): Promise<Page> {
    const { targetId } = await this.#send<{ targetId: string }>("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await this.#send<{ sessionId: string }>("Target.attachToTarget", { targetId, flatten: true });
    const workers: string[] = [];
    let preamble: string | undefined;
    const onPause = new Map<string, () => Promise<void>>();
    const listen = (session: string, who: string) => {
      this.#sessions.set(session, (method, params) => {
        if (method === "Runtime.consoleAPICalled") say(who + params.args.map((a: any) => a.value ?? a.description ?? "").join(" "));
        else if (method === "Runtime.exceptionThrown") {
          const what = who + (params.exceptionDetails.exception?.description ?? params.exceptionDetails.text);
          this.uncaught.push(what);
          say("uncaught: " + what);
        } else if (method === "Debugger.paused") {
          const go = onPause.get(session);
          onPause.delete(session);
          void go?.().catch(() => {});
        } else if (method === "Target.attachedToTarget") {
          const child = params.sessionId;
          if (params.targetInfo.type === "worker") workers.push(child);
          listen(child, "(" + params.targetInfo.type + ") ");
          void this.#send("Runtime.enable", {}, child).catch(() => {});
          void this.#send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, child).catch(() => {});
          if (params.waitingForDebugger) {
            const script = params.targetInfo.type === "worker" ? preamble : undefined;
            void (async () => {
              if (script !== undefined) {
                onPause.set(child, async () => {
                  const r = await this.#send("Runtime.evaluate", { expression: script, returnByValue: true }, child);
                  if (r.exceptionDetails) say(`(worker) preamble threw: ${r.exceptionDetails.exception?.description ?? r.exceptionDetails.text}`);
                  await this.#send("Debugger.disable", {}, child);
                  await this.#send("Debugger.resume", {}, child).catch(() => {});
                });
                await this.#send("Debugger.enable", {}, child);
                await this.#send("Debugger.setInstrumentationBreakpoint", { instrumentation: "beforeScriptExecution" }, child);
              }
              await this.#send("Runtime.runIfWaitingForDebugger", {}, child);
            })().catch(() => {});
          }
        }
      });
    };
    listen(sessionId, "");
    await this.#send("Runtime.enable", {}, sessionId);
    await this.#send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, sessionId);
    await this.#send("Page.enable", {}, sessionId);
    const loaded = new Promise<void>((resolve) => {
      const was = this.#sessions.get(sessionId)!;
      this.#sessions.set(sessionId, (method, params) => {
        if (method === "Page.loadEventFired") resolve();
        was(method, params);
      });
    });
    await this.#send("Page.navigate", { url }, sessionId);
    await loaded;
    return {
      id: targetId,
      evaluate: async <T>(expression: string) => {
        const r = await this.#send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, sessionId);
        if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description ?? r.exceptionDetails.text);
        return r.result.value as T;
      },
      workers,
      preamble: async (script) => {
        preamble = script;
        await this.#send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: script !== undefined, flatten: true }, sessionId);
      },
      cdp: (method: string, params: object = {}, session?: string) => this.#send(method, params, session ?? sessionId),
      quota: async (bytes?: number) => {
        const origin = new URL(url).origin;
        await this.#send("Storage.overrideQuotaForOrigin", bytes === undefined ? { origin } : { origin, quotaSize: bytes }, sessionId);
      },
      close: async () => {
        this.#sessions.delete(sessionId);
        await this.#send("Target.closeTarget", { targetId });
      },
    };
  }

  async close(): Promise<void> {
    const gone = this.#p.exitCode !== null || this.#p.signalCode !== null;
    const exited = gone ? Promise.resolve() : new Promise<void>((done) => this.#p.once("exit", () => done()));
    void this.#send("Browser.close").catch(() => {});
    if (!(await within(exited, 10000))) {
      this.#p.kill("SIGKILL");
      await within(exited, 10000);
    }
    this.#ws.close();
    if (process.platform !== "win32") killWhatHolds(this.#profile);
    forgetSingleton(this.#profile);
    forgetTemp(this.#profile);
    const until = Date.now() + 20000;
    for (let tries = 0; ; tries++) {
      try {
        rmSync(this.#profile, { recursive: true, force: true });
        return;
      } catch (e) {
        const code = (e as NodeJS.ErrnoException).code ?? String(e);
        if (tries === 0 && process.platform === "win32") killWhatHolds(this.#profile);
        if (Date.now() > until) {
          console.error(`     Chrome's profile ${this.#profile} is held still, and is left for later: ${code}`);
          try {
            appendFileSync(LEFT, this.#profile + "\n");
          } catch {
          }
          return;
        }
        await new Promise((done) => setTimeout(done, 200));
      }
    }
  }
}

function forgetSingleton(profile: string): void {
  try {
    const socket = readlinkSync(join(profile, "SingletonSocket"));
    const folder = dirname(socket);
    if (/^(org\.chromium\.Chromium|com\.google\.Chrome)\./.test(basename(folder))) rmSync(folder, { recursive: true, force: true });
  } catch {}
}

function chromeTemp(profile: string): string | undefined {
  const temp = profile + "-t";
  return process.platform !== "win32" && (temp + "/org.chromium.Chromium.XXXXXX/SingletonSocket").length >= 100 ? undefined : temp;
}

function forgetTemp(profile: string): void {
  const temp = chromeTemp(profile);
  if (temp) rmSync(temp, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}

function letGoOf(profile: string): void {
  forgetSingleton(profile);
  forgetTemp(profile);
  rmSync(profile, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}
