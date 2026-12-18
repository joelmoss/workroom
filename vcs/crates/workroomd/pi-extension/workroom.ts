// Tells Workroom's Agents tab what pi or oh-my-pi is doing in a Workroom terminal: the
// conversation, the last prompt, the tool running now, and its subagents with theirs: the ones
// oh-my-pi runs in its own process, and any `pi` or `omp` an agent's tool starts as a process of
// its own (pi's subagent extension does), which learns its conversation from the environment.
//
// pi and oh-my-pi have no hook commands as Claude Code and Codex do, so this writes each of their
// events in the shape of a Claude Code hook's input and runs `workroom hook pi|omp` with it on
// stdin, which hands it to the terminal's daemon. Whether the agent is working, waiting or done
// is not reported here: both programs report that themselves (OSC 7501).
//
// An approval oh-my-pi asks the user for is reported as a permission request, which `workroom
// hook omp` holds until Workroom answers it or its own dialog does; Workroom's answer is given to
// oh-my-pi as this extension's (`resolveToolApproval`), and the first answer wins. pi asks for
// none of its own.
//
// Outside Workroom only session lifecycle events are needed: keep the saved transcript open
// read-only so the daemon can recognize it without receiving any reports.
import { spawn } from "node:child_process";
import { closeSync, constants, existsSync, fstatSync, lstatSync, openSync } from "node:fs";
import { basename, dirname, join } from "node:path";

export type Program = "pi" | "omp";

/** The longest one report may take before its process is ended. */
const REPORT_TIMEOUT_MS = 2000;
/** The longest the agent's shutdown waits for its last reports. */
const SHUTDOWN_WAIT_MS = 3000;
/** The most reports waiting to be sent; one past it is dropped. */
const MAX_WAITING = 64;
/** The longest string sent of a tool's input: enough for a command or a path. */
const MAX_STRING = 4096;
/** How deep into a tool's input its strings are cut; anything deeper is left out. */
const MAX_DEPTH = 6;
/** The most of an approval's own text sent: more than Workroom shows, so it says when it cut one. */
const MAX_APPROVAL_TEXT = 64 * 1024;

type Payload = Record<string, unknown>;

/** Whether this process runs in a Workroom terminal: its daemon names itself there. */
function inWorkroom(): boolean {
  return Boolean(process.env.WORKROOM_PANE || process.env.WORKROOM_BIN_DIR);
}

/** The `workroom` to run: the terminal's own daemon's, else the one on PATH. */
function command(): string {
  const dir = process.env.WORKROOM_BIN_DIR;
  if (dir) {
    const own = join(dir, "workroom");
    if (existsSync(own)) return own;
  }
  return "workroom";
}

/** A cut between surrogate halves would leave JSON the hook cannot read. */
function cutText(value: string, limit: number): string {
  if (value.length <= limit) return value;
  const last = value.charCodeAt(limit - 1);
  return value.slice(0, last >= 0xd800 && last <= 0xdbff ? limit - 1 : limit);
}

/** `value` with every string cut to `MAX_STRING`, to `MAX_DEPTH` levels. */
function cut(value: unknown, depth = 0): unknown {
  if (typeof value === "string") return cutText(value, MAX_STRING);
  if (value === null || typeof value !== "object") return value;
  if (depth >= MAX_DEPTH) return undefined;
  if (Array.isArray(value)) return value.slice(0, 64).map((item) => cut(item, depth + 1));
  const out: Payload = {};
  for (const [key, item] of Object.entries(value as Payload)) {
    out[key] = cut(item, depth + 1);
  }
  return out;
}

/** A conversation: its id and the file it is kept in. */
type Conversation = { id: string; file: string | null };

/** The conversation this process last reported as its own, for a subagent whose file names none. */
let latest: Conversation | undefined;

/** The variables an agent leaves its conversation in, for the processes its tools start. */
const SESSION_VAR = "WORKROOM_AGENT_SESSION";
const TRANSCRIPT_VAR = "WORKROOM_AGENT_TRANSCRIPT";
const OWNER_VAR = "WORKROOM_AGENT_PID";
const PROGRAM_VAR = "WORKROOM_AGENT_PROGRAM";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * The conversation this process was started inside, when an agent's tool started it: read once,
 * before this process leaves its own. Everything such a process reports is a subagent's.
 */
const inherited: (Conversation & { program?: Program }) | undefined = (() => {
  // Pi's /reload evaluates this module again with the environment we set ourselves.
  if (process.env[OWNER_VAR] === String(process.pid)) return undefined;
  const id = process.env[SESSION_VAR];
  if (!id || !UUID.test(id)) return undefined;
  const program = process.env[PROGRAM_VAR];
  return {
    id,
    file: process.env[TRANSCRIPT_VAR] || null,
    program: program === "pi" || program === "omp" ? program : undefined,
  };
})();

/**
 * The kind of subagent a process of its own is, when its command line says: pi's subagent
 * extension gives each one its agent's prompt in a file named `prompt-<agent>.md`.
 */
function kindFromCommandLine(): string | undefined {
  const at = process.argv.indexOf("--append-system-prompt");
  const file = at >= 0 ? process.argv[at + 1] : undefined;
  return typeof file === "string" ? /^prompt-(.+)\.md$/.exec(basename(file))?.[1] : undefined;
}

/**
 * The conversation a subagent belongs to. oh-my-pi keeps a subagent's session in a folder named
 * for its parent's file (`<parent>.jsonl` beside `<parent>/<subagent>.jsonl`), so the outermost
 * such parent is the one the terminal shows; its id ends its file's name.
 */
function conversationOf(subagentFile: unknown): Conversation | undefined {
  if (typeof subagentFile !== "string" || subagentFile === "") return latest;
  let file = subagentFile;
  for (let depth = 0; depth < 8; depth += 1) {
    const parent = `${dirname(file)}.jsonl`;
    if (!existsSync(parent)) break;
    file = parent;
  }
  if (file === subagentFile) return latest;
  const id = /_([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$/i.exec(
    basename(file),
  )?.[1];
  return id ? { id, file } : latest;
}

/**
 * What Workroom shows a subagent as: its own name with its kind after it, as oh-my-pi's own list
 * has them ("WaiterAlpha [sonic]"), or the name alone when it already says the kind ("0-Explore").
 */
function subagentLabel(id: string, kind: unknown): string {
  if (typeof kind !== "string" || kind === "") return id;
  return id.toLowerCase().includes(kind.toLowerCase()) ? id : `${id} [${kind}]`;
}

/** Runs `workroom hook <program>` with `payload` on its stdin; settles when it ends, however. */
function run(program: Program, payload: Payload): Promise<void> {
  return new Promise((resolve) => {
    let text: string;
    try {
      text = JSON.stringify(payload);
    } catch {
      resolve();
      return;
    }
    try {
      const child = spawn(command(), ["hook", program], {
        stdio: ["pipe", "ignore", "ignore"],
      });
      const timer = setTimeout(() => {
        child.kill();
        resolve();
      }, REPORT_TIMEOUT_MS);
      const done = () => {
        clearTimeout(timer);
        resolve();
      };
      child.on("error", done);
      child.on("close", done);
      child.stdin?.on("error", () => {});
      child.stdin?.end(text);
      // A report still running never keeps the agent from exiting.
      child.unref();
    } catch {
      resolve();
    }
  });
}

/**
 * Runs `workroom hook omp` with a permission request on its stdin, which holds it until Workroom
 * answers, and gives what it printed: the decision, or nothing for none (answered in the
 * terminal, nobody in Workroom to answer, out of time). `started` is handed what ends it early,
 * which settles this at once with nothing. The hook ends itself within ten minutes, so nothing
 * here times it.
 */
function hold(payload: Payload, started: (release: () => void) => void): Promise<string> {
  return new Promise((resolve) => {
    let text: string;
    try {
      text = JSON.stringify(payload);
    } catch {
      resolve("");
      return;
    }
    try {
      const child = spawn(command(), ["hook", "omp"], {
        stdio: ["pipe", "pipe", "ignore"],
      });
      let printed = "";
      const done = () => resolve(printed);
      child.on("error", done);
      child.on("close", done);
      child.stdout?.setEncoding("utf8");
      child.stdout?.on("data", (chunk: string) => {
        printed += chunk;
      });
      child.stdin?.on("error", () => {});
      child.stdin?.end(text);
      // A held request never keeps the agent from exiting.
      child.unref();
      (child.stdout as { unref?: () => void } | null)?.unref?.();
      // Ended early, what it would print is wanted no longer, so its end is not waited for.
      started(() => {
        child.kill();
        resolve("");
      });
    } catch {
      resolve("");
    }
  });
}

/**
 * oh-my-pi's answer for what the hook printed, which is Claude Code's `PermissionRequest` output
 * whatever the program: "deny"; "once" for an allow; "session" for Workroom's Always allow.
 * None when it printed no decision.
 */
function answerOf(printed: string): "once" | "session" | "deny" | undefined {
  let decision: { behavior?: unknown; answer?: unknown } | undefined;
  try {
    decision = JSON.parse(printed)?.hookSpecificOutput?.decision;
  } catch {
    return undefined;
  }
  if (decision?.behavior === "deny") return "deny";
  if (decision?.behavior !== "allow") return undefined;
  return decision.answer === "session" ? "session" : "once";
}

// One report at a time, in the order the events came: one line for the process, since oh-my-pi
// loads this once for the conversation and again for each subagent.
let last: Promise<void> = Promise.resolve();
let waiting = 0;
// One approval at a time across those same runners: the daemon holds one request per terminal.
let holding: Promise<void> = Promise.resolve();

// The subset of the two extension APIs we use. Only Oh My Pi supplies agent and approvals.
type Context = {
  agent?: { kind: string; id: string; name?: string };
  cwd?: string;
  hasUI?: boolean;
  sessionManager?: {
    getSessionFile?: () => string | undefined;
    getSessionId?: () => string;
    getSessionName?: () => string | undefined;
  };
  resolveToolApproval?: (id: string, answer: "once" | "session" | "deny") => void;
};
type Handler = (event: Payload, ctx: Context) => unknown;
type ExtensionAPI = {
  on: (name: string, handler: Handler) => void;
  getSessionName?: () => string | undefined;
};

/** Workroom's extension for `program`: what its package exports as the default. */
export function workroom(program: Program) {
  return function extension(pi: ExtensionAPI): void {
    const on = (name: string, handler: Handler): void => {
      try {
        pi.on(name, (event, ctx) => {
          try {
            return handler(event, ctx);
          } catch {
            return undefined;
          }
        });
      } catch {
        // An event this program doesn't have.
      }
    };

    const moves = ["session_switch", "session_branch", "session_clear"];
    if (!inWorkroom()) {
      // No tools, prompts, approvals, environment changes or subprocesses outside Workroom.
      // The kernel releases this descriptor even on a crash. O_NONBLOCK protects against
      // a FIFO substitution. Bun uses that flag for ordinary reads too, so also set
      // O_APPEND, which has no effect without write access.
      let fd: number | undefined;
      const release = () => {
        if (fd === undefined) return;
        const held = fd;
        fd = undefined;
        closeSync(held);
      };
      // A write conflict can move omp to a sibling file without a session_switch.
      // Recheck at turn end without looking at the event's messages.
      const events = program === "omp" ? ["session_start", ...moves, "agent_end"] : ["session_start"];
      for (const event of events) {
        on(event, (_, ctx) => {
          if (ctx?.agent?.kind === "sub") return;
          release();
          const path = ctx?.sessionManager?.getSessionFile?.();
          if (typeof path !== "string" || !path.endsWith(".jsonl") || !lstatSync(path).isFile()) return;
          const opened = openSync(
            path,
            constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK | constants.O_APPEND,
          );
          try {
            if (fstatSync(opened).isFile()) fd = opened;
          } finally {
            if (fd === undefined) closeSync(opened);
          }
        });
      }
      on("session_shutdown", release);
      return;
    }

    const send = (payload: Payload | undefined): Promise<void> => {
      if (!payload || waiting >= MAX_WAITING) return last;
      waiting += 1;
      last = last
        // Status belongs to the outer conversation even when Pi starts omp or vice versa.
        .then(() => run(inherited?.program ?? program, payload))
        .then(() => {
          waiting -= 1;
        });
      return last;
    };

    // Approval ids are unique within one oh-my-pi runner, not across its subagents.
    const asked = new Map<string, (() => void) | undefined>();
    let runnerId: string | undefined;

    // Whether `ctx` is a subagent's: oh-my-pi loads this again for each one it spawns, and says
    // so in `ctx.agent`. pi has no subagents.
    const isSubagent = (ctx: Context): boolean => inherited !== undefined || ctx?.agent?.kind === "sub";

    // What every report carries. A subagent's is its conversation's, with the subagent named
    // (`agent_id`, `agent_type`) and nothing that would replace the conversation's own title.
    // None for a session that says neither who it is nor shows the terminal's UI.
    const base = (event: string, ctx: Context): Payload | undefined => {
      try {
        const sessions = ctx?.sessionManager;
        const file = sessions?.getSessionFile?.();
        if (isSubagent(ctx)) {
          // A process of its own is named by its pid; one in oh-my-pi's process by its own name.
          const within = ctx?.agent?.kind === "sub" ? ctx.agent.id : undefined;
          // Advisor and /btw tools borrow another agent's runner. They have no lifecycle of
          // their own, so a tool report would create a subagent that never stops.
          if (within && runnerId && within !== runnerId && event !== "PermissionRequest") {
            return undefined;
          }
          const conversation = inherited ?? conversationOf(file);
          const id = inherited ? [`pid-${process.pid}`, within].filter(Boolean).join(":") : within;
          if (!conversation || typeof id !== "string" || id === "") return undefined;
          return {
            hook_event_name: event,
            session_id: conversation.id,
            // A child may work in another folder. It never changes where the parent resumes.
            ...(conversation.file ? { transcript_path: conversation.file } : {}),
            agent_id: id,
            agent_type: within
              ? subagentLabel(within, ctx.agent?.name)
              : (kindFromCommandLine() ?? program),
          };
        }
        if (program === "omp" && !ctx?.agent && ctx?.hasUI === false) return undefined;
        const id = sessions?.getSessionId?.();
        if (typeof id !== "string" || id === "") return undefined;
        const title = pi.getSessionName?.() ?? sessions?.getSessionName?.();
        // Pi assigns a filename before the first turn writes anything. Keep the live id, but
        // publish a resume path only once saved, and check it again as the session ends.
        const path = typeof file === "string" && file !== "" ? file : null;
        if (
          event === "SessionStart" ||
          event === "SessionEnd" ||
          !latest ||
          latest.id !== id ||
          latest.file !== path
        ) {
          latest = { id, file: path && existsSync(path) ? path : null };
          // For a `pi` or `omp` one of this conversation's tools starts.
          if (UUID.test(id)) {
            process.env[SESSION_VAR] = id;
            process.env[OWNER_VAR] = String(process.pid);
            process.env[PROGRAM_VAR] = program;
            if (latest.file) process.env[TRANSCRIPT_VAR] = latest.file;
            else delete process.env[TRANSCRIPT_VAR];
          }
        }
        return {
          hook_event_name: event,
          session_id: id,
          transcript_path: latest.file,
          cwd: typeof ctx?.cwd === "string" ? ctx.cwd : process.cwd(),
          ...(typeof title === "string" && title !== "" ? { session_title: title } : {}),
        };
      } catch {
        return undefined;
      }
    };

    on("session_start", (_event, ctx) => {
      runnerId = ctx?.agent?.id;
      send(base(isSubagent(ctx) ? "SubagentStart" : "SessionStart", ctx));
    });
    // oh-my-pi moves to another conversation without a new `session_start`.
    for (const moved of moves) {
      on(moved, (_event, ctx) => {
        if (program === "omp" && !isSubagent(ctx)) send(base("SessionStart", ctx));
      });
    }
    on("before_agent_start", (event, ctx) => {
      // A revived subagent can start here without a session_start.
      runnerId ??= ctx?.agent?.id;
      // A subagent's prompt is its task, not what the user last asked.
      if (isSubagent(ctx)) return;
      const payload = base("UserPromptSubmit", ctx);
      if (payload && typeof event?.prompt === "string") payload.prompt = cut(event.prompt);
      send(payload);
    });
    on("tool_call", (event, ctx) => {
      const payload = base("PreToolUse", ctx);
      if (payload) {
        payload.tool_name = String(event?.toolName ?? "");
        payload.tool_use_id = String(event?.toolCallId ?? "");
        payload.tool_input = cut(event?.input) ?? {};
      }
      send(payload);
      // Nothing returned: the call is never blocked or changed.
    });
    on("tool_result", (event, ctx) => {
      const payload = base(event?.isError ? "PostToolUseFailure" : "PostToolUse", ctx);
      if (payload) {
        payload.tool_name = String(event?.toolName ?? "");
        payload.tool_use_id = String(event?.toolCallId ?? "");
      }
      send(payload);
      // Nothing returned: the result is never changed.
    });
    // A subagent that has finished its turn is done; one revived is added again by its next tool.
    on("agent_end", (_event, ctx) => {
      send(base(isSubagent(ctx) ? "SubagentStop" : "Stop", ctx));
    });
    if (program === "omp") {
      // An approval oh-my-pi asks the user for is held for Workroom to answer too, as a Claude
      // Code permission request is: its own dialog stays open, and the first answer wins. Not
      // one only its dialog may answer (a provider's safety check, a restricted folder, no UI).
      on("tool_approval_requested", (event, ctx) => {
        const id = event?.approvalId;
        if (event?.answerable !== true || typeof id !== "string") return;
        const payload = base("PermissionRequest", ctx);
        if (!payload) return;
        payload.tool_name = String(event.toolName ?? "");
        payload.tool_use_id = String(event.toolCallId ?? "");
        // Use the dialog itself, never input remembered by a provider's reusable tool call id.
        const prompt = event.prompt;
        if (!prompt || typeof prompt !== "object" || !("full" in prompt)) return;
        const { full } = prompt;
        const compact = "compact" in prompt ? prompt.compact : undefined;
        const session = "session" in prompt ? prompt.session : undefined;
        payload.approval = {
          ...(typeof full === "string" ? { text: cutText(full, MAX_APPROVAL_TEXT) } : {}),
          ...(typeof compact === "string" ? { compact: cutText(compact, MAX_APPROVAL_TEXT) } : {}),
          ...(typeof session === "string" ? { session } : {}),
        };
        asked.set(id, undefined);
        // After the reports before it, and not waited for: oh-my-pi opens its dialog once this
        // returns. One answered in the terminal meanwhile is not held at all.
        const reported = last;
        holding = holding
          .then(() => reported)
          .then(() => (asked.has(id) ? hold(payload, (release) => asked.set(id, release)) : ""))
          .then((printed) => {
            const answer = asked.delete(id) ? answerOf(printed) : undefined;
            if (answer) ctx.resolveToolApproval?.(id, answer);
          })
          .catch(() => {});
      });
      // Answered, here or in the terminal, or its call given up: nothing is left to hold.
      on("tool_approval_resolved", (event) => {
        const id = event?.approvalId;
        if (typeof id !== "string") return;
        asked.get(id)?.();
        asked.delete(id);
      });
    }
    // The one handler that waits, so the end is reported before the process goes; never longer
    // than `SHUTDOWN_WAIT_MS`, whatever is still waiting to be sent.
    on("session_shutdown", (_event, ctx) => {
      // Nothing is held past the session that asked.
      for (const release of asked.values()) release?.();
      asked.clear();
      // A subagent in this process is not waited for; one that is the process is, as it goes now.
      if (isSubagent(ctx) && !inherited) {
        send(base("SubagentStop", ctx));
        return undefined;
      }
      const sent = send(base(inherited ? "SubagentStop" : "SessionEnd", ctx));
      return Promise.race([
        sent,
        new Promise<void>((resolve) => {
          const timer = setTimeout(resolve, SHUTDOWN_WAIT_MS);
          (timer as { unref?: () => void }).unref?.();
        }),
      ]);
    });
  };
}
