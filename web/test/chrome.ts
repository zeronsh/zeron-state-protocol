// Headless Chrome, driven over the DevTools protocol with nothing but Node: pages opened, closed, and asked to evaluate.

import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, delimiter, dirname, join } from "node:path";

// Profiles this checkout's tests made and could not remove as their Chrome closed, held still: each removed as soon as it
// can be, as a Chrome is launched after; none but these, for others' are others' to remove.
export const LEFT = new URL("../../build/chrome-left.txt", import.meta.url);
function removeLeft(): void {
  let left: string[];
  try {
    left = readFileSync(LEFT, "utf8").split("\n").filter(Boolean);
  } catch {
    return; // none
  }
  const still = left.filter((profile) => {
    try {
      rmSync(profile, { recursive: true, force: true });
      return false;
    } catch {
      return true; // held still: next time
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

/** Where Chrome is: $CHROME, or wherever the platform keeps it. */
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
  /** Evaluates an expression, waiting for it if it is a promise, and gives back its value as JSON allows. */
  evaluate<T = unknown>(expression: string): Promise<T>;
  /** Says how much the page's origin may store, or, with none, lets it have what it would. */
  quota(bytes?: number): Promise<void>;
  /** The DevTools sessions of the page's workers, as they were attached, and a way to ask anything of one. */
  readonly workers: string[];
  /**
   * Has every worker the page starts from now on, until said otherwise, evaluate this before its own script runs: so that
   * a test may make the platform under it misbehave as it may, or watch what it does.
   */
  preamble(script: string | undefined): Promise<void>;
  cdp<T = any>(method: string, params?: object, session?: string): Promise<T>;
  close(): Promise<void>;
}

// Whether `p` settles within `ms`: its timer let go of once it does, so that nothing is kept waiting for it after.
async function within(p: Promise<unknown>, ms: number): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<boolean>((done) => (timer = setTimeout(() => done(false), ms)));
  try {
    return await Promise.race([p.then(() => true), late]);
  } finally {
    clearTimeout(timer);
  }
}

// What a Chrome ran, its renderers, zygote, GPU and crash reporting, outlives it if it is killed, and holds its profile's
// files, or writes them again once they are gone: each is started with --user-data-dir naming the profile, and is
// killed by it; and nothing else is, as nothing else names it so. (On Windows, of chrome.exe alone, by the profile's own
// name, which is the same in a path of short names and of long ones, and has nothing in it a pattern would read.)
function killWhatHolds(profile: string): void {
  if (process.platform !== "win32") {
    const escaped = profile.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    try {
      execFileSync("pkill", ["-KILL", "-f", "--", `--user-data-dir=${escaped}( |$)`], { stdio: "ignore", timeout: 10000 });
    } catch {
      // none left, as is most often so
    }
    return;
  }
  const name = basename(profile).replace(/'/g, "''");
  const command = `Get-CimInstance Win32_Process -Filter "Name = 'chrome.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains('--user-data-dir=') -and $_.CommandLine.Contains('${name}') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }`;
  try {
    execFileSync("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", command], { stdio: "ignore", timeout: 20000 });
  } catch {
    // nothing more to be done: the profile is let go of, or said not to be, as it may
  }
}

export class Chrome {
  #p: ChildProcess;
  #ws: WebSocket;
  #profile: string;
  #next = 0;
  #waiting = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  #sessions = new Map<string, (method: string, params: any) => void>();
  /** What pages and their workers threw that nothing caught, since this was last emptied: each a failure of the test. */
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
  }

  /** With `throttled`, hidden tabs are held back as Chrome holds them back for anyone, and `flags` are added. */
  static async launch(options: { throttled?: boolean; flags?: string[] } = {}): Promise<Chrome> {
    const bin = findChrome();
    if (!bin) throw new Error("no Chrome here: set CHROME to where it is");
    try {
      return await Chrome.#launch(bin, options.flags ?? [], options.throttled === true);
    } catch (e) {
      // A machine may not give a browser what its sandbox is made of; nothing but the tests' own page is loaded here.
      if (!/sandbox/i.test(String(e))) throw e;
      return await Chrome.#launch(bin, [...(options.flags ?? []), "--no-sandbox"], options.throttled === true);
    }
  }

  static async #launch(bin: string, more: string[], throttled: boolean): Promise<Chrome> {
    removeLeft();
    const profile = mkdtempSync(join(tmpdir(), "zsp-chrome-"));
    // Every page here is a tab of one window, so all but the last opened are hidden; and the first, hidden as soon as a
    // second opens, is most often the one whose worker runs the node. A hidden tab's timers are held back, and on macOS
    // its renderer, workers and all, is run at the least priority there is, so that on a busy machine a node that runs
    // in milliseconds took tens of seconds (browser_tabs 5 to 30 s, against 1.5 to 5 s with these, on CI's macOS):
    // which is Chrome's scheduling of tabs nobody is looking at, not what these tests are of.
    const background = ["--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows"];
    const flags = ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--disable-gpu", ...(throttled ? [] : background), ...more];
    // Chrome's own temporary files in a folder of this profile's, let go of with it, rather than the system's: one it is
    // killed before it unlinks, `.org.chromium.Chromium.*` (or on Windows its `scoped_dir*` folders and `*.tmp` files),
    // is not left behind. Where that folder's path would make its singleton socket's too long (104 bytes on macOS, under
    // a long TMPDIR), forgetSingleton sees to that socket alone. Windows' Chrome asks TMP and TEMP, the rest TMPDIR.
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
        letGoOf(profile); // nothing else will: there is no Chrome to close
        reject(new Error(`Chrome exited with ${code}: ${err}`));
      });
    });
    const ws = new WebSocket(url);
    await new Promise((resolve, reject) => ((ws.onopen = resolve), (ws.onerror = reject)));
    return new Chrome(p, ws, profile);
  }

  // Nothing is asked of a browser whose socket has closed: it is said to have gone. (What was asked before it went, and
  // not answered, is not: a page closed since may never answer what was asked of it, and nobody waits on that; nor does
  // close, which waits for the browser to exit, not for it to answer.)
  #send<T = any>(method: string, params: object = {}, sessionId?: string): Promise<T> {
    if (this.#ws.readyState !== WebSocket.OPEN) return Promise.reject(new Error("Chrome has gone"));
    const id = ++this.#next;
    this.#ws.send(JSON.stringify({ id, method, params, sessionId }));
    return new Promise((resolve, reject) => this.#waiting.set(id, { resolve, reject }));
  }

  /** The browser's process, and its profile: for a test of what is left of it when it goes. */
  get pid(): number | undefined {
    return this.#p.pid;
  }
  get profile(): string {
    return this.#profile;
  }

  /** Opens a page, whose console is said to `say`. */
  async open(url: string, say: (line: string) => void = console.log): Promise<Page> {
    const { targetId } = await this.#send<{ targetId: string }>("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await this.#send<{ sessionId: string }>("Target.attachToTarget", { targetId, flatten: true });
    // What a page or any of its workers says is said.
    const workers: string[] = [];
    let preamble: string | undefined;
    const onPause = new Map<string, () => Promise<void>>(); // a worker's, paused to be given its preamble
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
          void this.#send("Runtime.enable", {}, child).catch(() => {}); // or gone already
          void this.#send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, child).catch(() => {});
          if (params.waitingForDebugger) {
            // Paused as it starts: and, with a preamble, again just before its script runs, which is when its global
            // scope is there to evaluate the preamble in.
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
            })().catch(() => {}); // gone already, as a page loaded again takes its workers with it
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

  /**
   * Closes it, and lets go of its profile, however it goes: asked to close, it may go before it answers, or have gone
   * already, killed or crashed; and its profile may be held a while by what it ran, as on Windows its renderer and GPU
   * processes hold their files after it has gone.
   */
  async close(): Promise<void> {
    // Told to close, it goes, whether it answers or not; if it has not gone within 10 s, as one that is stuck may not,
    // it is made to. (An exit already said, by a code or a signal, is not said again.)
    const gone = this.#p.exitCode !== null || this.#p.signalCode !== null;
    const exited = gone ? Promise.resolve() : new Promise<void>((done) => this.#p.once("exit", () => done()));
    void this.#send("Browser.close").catch(() => {}); // answered or not, as it may go first
    if (!(await within(exited, 10000))) {
      this.#p.kill("SIGKILL");
      await within(exited, 10000);
    }
    this.#ws.close();
    // What it ran goes with it, as it does when it closes itself; and lets go of the profile soon after, but not at
    // once: the profile is let go of within 20 s, and said not to be if it is not, rather than fail what has passed.
    if (process.platform !== "win32") killWhatHolds(this.#profile);
    forgetSingleton(this.#profile);
    forgetTemp(this.#profile);
    const until = Date.now() + 20000;
    for (let tries = 0; ; tries++) {
      try {
        rmSync(this.#profile, { recursive: true, force: true });
        return;
      } catch (e) {
        // Held, however it is said: Node says only EPERM, ENOTEMPTY, ENOTDIR or EACCES of what it could not remove, and
        // UNKNOWN of anything else, as Windows' sharing violations.
        const code = (e as NodeJS.ErrnoException).code ?? String(e);
        if (tries === 0 && process.platform === "win32") killWhatHolds(this.#profile);
        if (Date.now() > until) {
          // Left for now, as a browser's processes may outlive it a long while on a busy machine (Windows runs a closed
          // tab's renderer at the least priority there is): tried again as each Chrome is launched after.
          console.error(`     Chrome's profile ${this.#profile} is held still, and is left for later: ${code}`);
          try {
            appendFileSync(LEFT, this.#profile + "\n");
          } catch {
            // no build directory: left, then, as before
          }
          return;
        }
        await new Promise((done) => setTimeout(done, 200));
      }
    }
  }
}

// Where Chrome on Linux and macOS keeps the socket that makes it one browser to a profile: a folder of its own in the
// system's temporary folder, `org.chromium.Chromium.*` (`com.google.Chrome.*` of Google's), which the profile names by a link. A Chrome that closes itself
// lets go of it; one killed, or one that failed, does not: so it is let go of here with the profile, whatever became of
// Chrome. (Not by moving Chrome's temporary folder into the profile: the socket's path would be too long on macOS.)
function forgetSingleton(profile: string): void {
  try {
    const socket = readlinkSync(join(profile, "SingletonSocket"));
    const folder = dirname(socket);
    if (/^(org\.chromium\.Chromium|com\.google\.Chrome)\./.test(basename(folder))) rmSync(folder, { recursive: true, force: true });
  } catch {} // none, as on Windows, or gone with Chrome
}

// The folder of Chrome's own temporary files, beside its profile: none where the singleton socket's path in it would be
// longer than a socket's may be (Windows' Chrome keeps no such socket).
function chromeTemp(profile: string): string | undefined {
  const temp = profile + "-t";
  return process.platform !== "win32" && (temp + "/org.chromium.Chromium.XXXXXX/SingletonSocket").length >= 100 ? undefined : temp;
}

function forgetTemp(profile: string): void {
  const temp = chromeTemp(profile);
  if (temp) rmSync(temp, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}

// A profile Chrome never came up on, and what it made of it.
function letGoOf(profile: string): void {
  forgetSingleton(profile);
  forgetTemp(profile);
  rmSync(profile, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
}
