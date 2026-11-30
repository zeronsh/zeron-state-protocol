// What the browser tests serve: the test page's bundle, built for this run alone into a folder of its own and read into
// memory once, so that nothing another run builds, in this checkout or another, is ever served cut short. And a page
// readied: its script has run, or the page fails at once saying why.

import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Chrome, Page } from "./chrome.ts";
import { ROOT } from "./procs.ts";

/** Builds web/build.ts --test for this run: each file it makes, by its name. */
export function testBundle(): Map<string, Buffer> {
  const dir = mkdtempSync(join(tmpdir(), "zsp-bundle-"));
  try {
    execFileSync(process.execPath, [join(ROOT, "web", "build.ts"), "--test", "--out", dir], { stdio: "inherit" });
    return new Map(readdirSync(dir).map((name) => [name, readFileSync(join(dir, name))]));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/**
 * Whether a page loaded has defined window.zsp, which its script, a module with nothing to wait for, has done by the time
 * the page has loaded, which Chrome.open waits for: so one that has not fails at once, saying what the page threw.
 */
export async function ready(chrome: Chrome, p: Page): Promise<void> {
  const r = await p.evaluate<{ zsp: boolean; state: string; href: string }>("({ zsp: !!window.zsp, state: document.readyState, href: location.href })");
  if (r.zsp) return;
  throw new Error(`the page at ${r.href} (${r.state}) has no window.zsp: ${chrome.uncaught.length > 0 ? `it threw ${chrome.uncaught.join("; ")}` : "its script did not run"}`);
}
