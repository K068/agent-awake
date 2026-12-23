// agent-awake Pi extension: keep macOS awake (including lid-closed) while a Pi run is active.
// Calls ~/.local/bin/agent-awake sequentially per session so fast start/stop events never race.

import { spawn } from "node:child_process";
import * as os from "node:os";
import * as path from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const AGENT_AWAKE_BIN = process.env.AGENT_AWAKE_BIN || path.join(os.homedir(), ".local", "bin", "agent-awake");
const TOUCH_INTERVAL_MS = 5000;
const SHUTDOWN_TIMEOUT_MS = 4000;

interface HookPayload {
  session_id: string;
  transcript_path?: string;
}

function getPayload(ctx: ExtensionContext): HookPayload | null {
  const sm = ctx.sessionManager;
  const sessionId = typeof sm?.getSessionId === "function" ? sm.getSessionId() : "";
  if (!sessionId || typeof sessionId !== "string") return null;
  const sessionFile = typeof sm?.getSessionFile === "function" ? sm.getSessionFile() : null;
  const payload: HookPayload = { session_id: sessionId };
  if (typeof sessionFile === "string" && sessionFile.length > 0) {
    payload.transcript_path = sessionFile;
  }
  return payload;
}

function callAgentAwake(action: "start" | "touch" | "stop", payload: HookPayload, timeoutMs = 5000): Promise<void> {
  return new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve();
    };

    const child = spawn(AGENT_AWAKE_BIN, [action, "pi"], {
      stdio: ["pipe", "ignore", "ignore"],
      env: process.env,
    });

    const timer = setTimeout(() => {
      try {
        child.kill("SIGTERM");
      } catch {
        // Ignore
      }
      finish();
    }, timeoutMs);

    child.once("error", finish);
    child.once("close", finish);

    try {
      child.stdin.on("error", () => {});
      child.stdin.end(JSON.stringify(payload));
    } catch {
      finish();
    }
  });
}

export default function (pi: ExtensionAPI): void {
  let queue: Promise<void> = Promise.resolve();
  const activeSessions = new Map<string, HookPayload>();
  const lastTouchAt = new Map<string, number>();

  const enqueue = (action: "start" | "touch" | "stop", payload: HookPayload, timeoutMs = 5000): Promise<void> => {
    queue = queue.then(
      () => callAgentAwake(action, payload, timeoutMs),
      () => callAgentAwake(action, payload, timeoutMs),
    );
    return queue;
  };

  const ensureStarted = (ctx: ExtensionContext): void => {
    const payload = getPayload(ctx);
    if (!payload) return;
    const sid = payload.session_id;
    const now = Date.now();
    if (activeSessions.has(sid)) {
      activeSessions.set(sid, payload);
      if (now - (lastTouchAt.get(sid) ?? 0) >= TOUCH_INTERVAL_MS) {
        lastTouchAt.set(sid, now);
        void enqueue("touch", payload);
      }
      return;
    }
    activeSessions.set(sid, payload);
    lastTouchAt.set(sid, now);
    void enqueue("start", payload);
  };

  const touch = (ctx: ExtensionContext): void => {
    const payload = getPayload(ctx);
    if (!payload) return;
    const sid = payload.session_id;
    if (!activeSessions.has(sid)) return;
    const now = Date.now();
    if (now - (lastTouchAt.get(sid) ?? 0) < TOUCH_INTERVAL_MS) return;
    activeSessions.set(sid, payload);
    lastTouchAt.set(sid, now);
    void enqueue("touch", payload);
  };

  const stopSession = (payload: HookPayload, timeoutMs = 5000): Promise<void> => {
    const sid = payload.session_id;
    if (!activeSessions.has(sid)) return queue;
    activeSessions.delete(sid);
    lastTouchAt.delete(sid);
    return enqueue("stop", payload, timeoutMs);
  };

  pi.on("before_agent_start", (_event, ctx) => {
    ensureStarted(ctx);
  });

  // Idle sendMessage({ triggerTurn: true }) skips before_agent_start.
  pi.on("agent_start", (_event, ctx) => {
    ensureStarted(ctx);
  });

  pi.on("turn_start", (_event, ctx) => {
    touch(ctx);
  });

  pi.on("tool_execution_end", (_event, ctx) => {
    touch(ctx);
  });

  pi.on("turn_end", (_event, ctx) => {
    touch(ctx);
  });

  pi.on("session_before_compact", (_event, ctx) => {
    touch(ctx);
  });

  pi.on("session_compact", (_event, ctx) => {
    touch(ctx);
  });

  // agent_end can still be followed by auto-retry, compaction, or queued follow-ups.
  // agent_settled is Pi's final idle boundary (including aborted runs).
  pi.on("agent_settled", (_event, ctx) => {
    if (typeof ctx.isIdle === "function" && !ctx.isIdle()) return;
    const payload = getPayload(ctx);
    if (!payload) return;
    void stopSession(payload);
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    const current = getPayload(ctx);
    const pending: HookPayload[] = [];
    if (current && activeSessions.has(current.session_id)) {
      pending.push(current);
    }
    for (const [sid, saved] of activeSessions) {
      if (!current || sid !== current.session_id) {
        pending.push(saved);
      }
    }
    if (pending.length === 0) return;

    let lastPromise: Promise<void> = queue;
    for (const p of pending) {
      lastPromise = stopSession(p, SHUTDOWN_TIMEOUT_MS);
    }
    await Promise.race([
      lastPromise,
      new Promise<void>((resolve) => setTimeout(resolve, SHUTDOWN_TIMEOUT_MS)),
    ]);
  });
}
