// node --experimental-strip-types --test workroom.test.mjs
import assert from "node:assert/strict";
import childProcess from "node:child_process";
import { EventEmitter } from "node:events";
import fs, { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import { test } from "node:test";
import { setImmediate as flush } from "node:timers/promises";

const rootId = "15448090-94c3-4426-993a-35fea2c43071";
const childId = "b1f73d26-1479-4f19-9690-256cb38ffbf2";
const main = { kind: "main", id: "Main", name: "main", depth: 0 };
const sub = { kind: "sub", id: "Scout", name: "explore", depth: 1, parentId: "Main" };

// Intercept only the CLI boundary. Capture the JSON written to stdin, close ordinary reports
// immediately, and let each test decide when a held hook prints an answer or exits.
function terminal(t) {
  const env = process.env;
  process.env = { ...env, WORKROOM_PANE: "test" };
  delete process.env.WORKROOM_BIN_DIR;
  for (const key of Object.keys(env)) {
    if (key.startsWith("WORKROOM_AGENT_")) delete process.env[key];
  }
  const hooks = [];
  t.mock.method(childProcess, "spawn", (_command, [verb, program], { stdio }) => {
    const child = new EventEmitter();
    child.stdin = new PassThrough();
    child.stdout = new PassThrough();
    child.unref = () => {};
    child.kill = () => (child.killed = true);
    child.stdin.once("data", (text) => {
      const payload = JSON.parse(text);
      hooks.push({ program, payload, child, verb });
      if (stdio[1] !== "pipe") child.emit("close");
    });
    return child;
  });
  syncBuiltinESMExports();
  t.after(() => {
    t.mock.restoreAll();
    syncBuiltinESMExports();
    process.env = env;
  });
  return hooks;
}

function context(agent, file, id = rootId) {
  return {
    agent,
    cwd: id === rootId ? "/project" : "/child-worktree",
    sessionManager: {
      getSessionFile: () => file,
      getSessionId: () => id,
      getSessionName: () => (id === rootId ? "Parent" : "Child"),
    },
    answers: [],
    resolveToolApproval(approvalId, answer) {
      this.answers.push([approvalId, answer]);
    },
  };
}

function bind(extension, ctx) {
  const handlers = new Map();
  extension({ on: (name, handler) => handlers.set(name, handler) });
  return (type, fields = {}, source = ctx) => handlers.get(type)({ type, ...fields }, source);
}

const events = (hooks) => hooks.map(({ payload }) => payload.hook_event_name);
const call = { toolName: "bash", toolCallId: "shared", input: { command: "old command" } };
const approval = {
  toolName: "bash",
  toolCallId: call.toolCallId,
  answerable: true,
  approvalId: "first",
  prompt: { full: "Run the new command?", compact: "new command", session: "Allow bash" },
};

function answer(hook, decision) {
  hook.child.stdout.write(JSON.stringify({ hookSpecificOutput: { decision } }));
  hook.child.emit("close");
}

for (const program of ["pi", "omp"]) {
  test(`${program} outside Workroom marks only the current saved transcript, without hooks`, async (t) => {
    const hooks = terminal(t);
    delete process.env.WORKROOM_PANE;
    const folder = mkdtempSync(join(tmpdir(), "wr-presence-"));
    t.after(() => rmSync(folder, { recursive: true }));
    const first = join(folder, "first.jsonl");
    const second = join(folder, "second.jsonl");
    const link = join(folder, "linked.jsonl");
    writeFileSync(first, "first");
    writeFileSync(second, "second");
    fs.symlinkSync(first, link);
    const extension = (await import(`./${program}.ts`)).default;
    const opened = t.mock.method(fs, "openSync");
    syncBuiltinESMExports();
    const live = () => {
      const descriptors = new Set();
      for (const { arguments: [path, flags], result } of opened.mock.calls) {
        if (result === undefined || !path.startsWith(folder)) continue;
        assert.equal(flags & (fs.constants.O_WRONLY | fs.constants.O_RDWR), 0);
        assert.ok(flags & fs.constants.O_NONBLOCK);
        assert.ok(flags & fs.constants.O_APPEND);
        descriptors.add(result);
      }
      return [...descriptors].flatMap((fd) => {
        try {
          return [fs.fstatSync(fd).ino];
        } catch (error) {
          assert.equal(error.code, "EBADF");
          return [];
        }
      });
    };
    const handlers = new Map();
    extension({ on: (name, handler) => handlers.set(name, handler) });
    const fire = (name, file, agent = program === "omp" ? main : undefined) =>
      handlers.get(name)?.({ type: name }, context(agent, file));
    fire("session_start", first);
    assert.deepEqual(live(), [fs.statSync(first).ino]);
    if (program === "omp") {
      fire("session_switch", second);
      fire("session_start", first, sub);
      assert.deepEqual(live(), [fs.statSync(second).ino]);
      // When another writer owns second, omp saves to a sibling without a switch.
      fire("agent_end", first);
      assert.deepEqual(live(), [fs.statSync(first).ino]);
      fire("session_clear", undefined);
    } else {
      fire("session_shutdown", first);
    }
    assert.deepEqual(live(), []);
    for (const path of [undefined, join(folder, "unsaved.jsonl"), folder, link]) {
      fire("session_start", path);
      assert.deepEqual(live(), []);
    }
    fire("session_start", second);
    fire("session_shutdown", second);
    assert.deepEqual(live(), []);
    for (const name of ["tool_call", "tool_result", "before_agent_start",
      "tool_approval_requested", "tool_approval_resolved"]) {
      assert.equal(handlers.has(name), false, name);
    }
    assert.deepEqual(hooks, []);
    assert.equal(process.env.WORKROOM_AGENT_SESSION, undefined);
  });
}

test("Pi reloading in its own process still reports the main conversation and its next prompt", async (t) => {
  const hooks = terminal(t);
  const ctx = context(undefined, import.meta.filename);
  const pi = bind((await import("./pi.ts")).default, ctx);
  pi("session_start");
  await pi("session_shutdown");
  // Pi evaluates the entire module again, not just its extension factory.
  const reloaded = bind((await import("./workroom.ts?reload")).workroom("pi"), ctx);
  reloaded("session_start");
  reloaded("before_agent_start", { prompt: "After reload" });
  reloaded("tool_call", call);
  reloaded("tool_result", { ...call, isError: true });
  reloaded("agent_end");
  await reloaded("session_shutdown");
  assert.deepEqual(events(hooks), [
    "SessionStart", "SessionEnd", "SessionStart", "UserPromptSubmit", "PreToolUse",
    "PostToolUseFailure", "Stop", "SessionEnd",
  ]);
  assert.equal(hooks[3].payload.prompt, "After reload");
  for (const { verb, program, payload } of hooks) {
    assert.equal(verb, "hook");
    assert.equal(program, "pi");
    assert.equal(payload.session_id, rootId);
    assert.equal(payload.transcript_path, import.meta.filename);
    assert.equal(payload.agent_id, undefined);
  }
});

for (const [parent, child] of [["pi", "omp"], ["omp", "pi"]]) {
  test(`${child} spawned by ${parent} reports under the parent without changing its cwd`, async (t) => {
    const hooks = terminal(t);
    const root = bind(
      (await import(`./${parent}.ts`)).default,
      context(parent === "omp" ? main : undefined, import.meta.filename),
    );
    root("session_start");
    await flush();
    // Start with exactly the environment the parent published, but a different owner pid.
    process.env.WORKROOM_AGENT_PID = String(process.pid + 1);
    const extension = (await import(`./workroom.ts?child=${child}`)).workroom(child);
    const ctx = context(child === "omp" ? main : undefined, undefined, childId);
    const run = bind(extension, ctx);
    run("session_start");
    run("before_agent_start", { prompt: "Not the user's prompt" });
    run("tool_call", call);
    if (child === "omp") {
      run("tool_approval_requested", approval);
      await flush();
      answer(hooks.at(-1), { behavior: "allow" });
      await flush();
      assert.deepEqual(ctx.answers, [["first", "once"]]);
    }
    await run("session_shutdown");
    assert.deepEqual(events(hooks), [
      "SessionStart", "SubagentStart", "PreToolUse",
      ...(child === "omp" ? ["PermissionRequest"] : []), "SubagentStop",
    ]);
    for (const { program, payload } of hooks.slice(1)) {
      assert.equal(program, payload.hook_event_name === "PermissionRequest" ? "omp" : parent);
      assert.equal(payload.session_id, rootId);
      assert.equal(payload.agent_id, `pid-${process.pid}`);
      assert.equal(payload.agent_type, child);
      assert.equal(payload.cwd, undefined);
      assert.equal(payload.session_title, undefined);
    }
  });
}

test("only real omp runners get subagent rows, including depth-zero clones", async (t) => {
  const hooks = terminal(t);
  const omp = (await import("./omp.ts")).default;
  const root = bind(omp, context(main));
  root("session_start");
  for (const id of ["advisor", "btw"]) {
    const side = context({ ...sub, id, name: id, depth: 0 });
    root("tool_call", call, side);
    root("tool_result", call, side);
  }
  const clone = bind(omp, context({ ...sub, depth: 0 }, undefined, childId));
  clone("session_start");
  clone("before_agent_start", { prompt: "A task" });
  clone("tool_call", call);
  clone("tool_result", call);
  clone("agent_end");
  root("agent_end");
  await root("session_shutdown");
  assert.deepEqual(events(hooks), [
    "SessionStart", "SubagentStart", "PreToolUse", "PostToolUse", "SubagentStop", "Stop", "SessionEnd",
  ]);
  for (const { payload } of hooks.slice(1, 5)) {
    assert.equal(payload.session_id, rootId);
    assert.equal(payload.agent_id, sub.id);
    assert.equal(payload.agent_type, "Scout [explore]");
    assert.equal(payload.cwd, undefined);
  }
});

test("unsaved sessions keep live identity and detail but never publish a resume path", async (t) => {
  const hooks = terminal(t);
  const dir = mkdtempSync(join(tmpdir(), "workroom-pi-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const path = join(dir, "deferred.jsonl");
  for (const [program, file] of [["omp", undefined], ["pi", undefined], ["pi", path]]) {
    const run = bind(
      (await import(`./${program}.ts`)).default,
      context(program === "omp" ? main : undefined, file),
    );
    run("session_start");
    run("before_agent_start", { prompt: "Live detail" });
    await run("session_shutdown");
    assert.deepEqual(events(hooks), ["SessionStart", "UserPromptSubmit", "SessionEnd"]);
    assert.equal(hooks[1].payload.prompt, "Live detail");
    for (const { payload } of hooks) {
      assert.equal(payload.session_id, rootId);
      assert.equal(payload.transcript_path, null);
    }
    hooks.length = 0;
  }
  const pi = bind((await import("./pi.ts")).default, context(undefined, path));
  pi("session_start");
  writeFileSync(path, "{}\n");
  pi("agent_end");
  await pi("session_shutdown");
  assert.deepEqual(hooks.map(({ payload }) => payload.transcript_path), [null, path, path]);
});

test("omp uses each approval's own text, even when the provider reuses a tool call id", async (t) => {
  const hooks = terminal(t);
  const ctx = context(main);
  const run = bind((await import("./omp.ts")).default, ctx);
  run("tool_call", call);
  run("tool_approval_requested", { ...approval, approvalId: "local", answerable: false });
  for (const [id, decision] of [
    ["once", { behavior: "allow" }],
    ["session", { behavior: "allow", answer: "session" }],
    ["deny", { behavior: "deny" }],
    ["no answer", undefined],
  ]) {
    assert.equal(run("tool_approval_requested", { ...approval, approvalId: id }), undefined);
    await flush();
    const request = hooks.at(-1);
    assert.deepEqual(request.payload.approval, {
      text: approval.prompt.full, compact: approval.prompt.compact, session: approval.prompt.session,
    });
    assert.equal(request.payload.tool_input, undefined);
    answer(request, decision);
  }
  await flush();
  assert.deepEqual(ctx.answers, [["once", "once"], ["session", "session"], ["deny", "deny"]]);
  assert.deepEqual(events(hooks), ["PreToolUse", ...Array(4).fill("PermissionRequest")]);
  assert.deepEqual(hooks[0].payload.tool_input, call.input);
});

test("local answers cancel active and queued hooks, and shutdown beats late decisions", async (t) => {
  const hooks = terminal(t);
  const ctx = context(main);
  const run = bind((await import("./omp.ts")).default, ctx);
  run("tool_approval_requested", approval);
  run("tool_approval_requested", { ...approval, approvalId: "queued" });
  run("tool_approval_requested", {
    ...approval, approvalId: "last", prompt: { full: "Last request" },
  });
  run("tool_approval_resolved", { approvalId: "queued" });
  await flush();
  assert.deepEqual(events(hooks), ["PermissionRequest"]);
  run("tool_approval_resolved", { approvalId: "first" });
  assert.equal(hooks[0].child.killed, true);
  answer(hooks[0], { behavior: "allow" });
  await flush();
  assert.deepEqual(events(hooks), ["PermissionRequest", "PermissionRequest"]);
  assert.deepEqual(hooks[1].payload.approval, { text: "Last request" });
  await run("session_shutdown");
  assert.equal(hooks[1].child.killed, true);
  answer(hooks[1], { behavior: "allow" });
  await flush();
  assert.deepEqual(ctx.answers, []);
});

test("parallel omp runners share the terminal's hold but answer their own approval ids", async (t) => {
  const hooks = terminal(t);
  const omp = (await import("./omp.ts")).default;
  const primary = context(main);
  const worker = context(sub, undefined, childId);
  const root = bind(omp, primary);
  const task = bind(omp, worker);
  root("session_start");
  root("tool_approval_requested", approval);
  task("tool_approval_requested", approval);
  await flush();
  assert.deepEqual(events(hooks), ["SessionStart", "PermissionRequest"]);
  answer(hooks[1], { behavior: "deny" });
  await flush();
  assert.equal(hooks[2].payload.agent_id, sub.id);
  answer(hooks[2], { behavior: "allow" });
  await flush();
  assert.deepEqual(primary.answers, [["first", "deny"]]);
  assert.deepEqual(worker.answers, [["first", "once"]]);
});

test("prompt, nested tool input and approval cuts never split a surrogate pair", async (t) => {
  const hooks = terminal(t);
  const run = bind((await import("./omp.ts")).default, context(main));
  const prefix = "a".repeat(4095);
  const long = "b".repeat(65535);
  const astral = "\u{20000}";
  run("before_agent_start", { prompt: prefix + astral });
  run("tool_call", { ...call, input: { paths: [prefix + astral] } });
  run("tool_approval_requested", { ...approval, prompt: { full: long + astral, compact: long + astral } });
  await flush();
  assert.equal(hooks[0].payload.prompt, prefix);
  assert.equal(hooks[1].payload.tool_input.paths[0], prefix);
  assert.deepEqual(hooks[2].payload.approval, { text: long, compact: long });
  await run("session_shutdown");
});
