import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../src/web/host.js", import.meta.url), "utf8");
const { HostConnection, connectHost } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString("base64")}`
);
const tick = () => new Promise((resolve) => queueMicrotask(resolve));

// Closing a document before its send microtask must not execute a host mutation.
{
  const sent = [];
  const connection = new HostConnection((message) => sent.push(message));
  const request = connection.request("metadata.save", { values: { notes: "draft" } });
  const rejected = assert.rejects(request, /关闭/);
  connection.close();
  await rejected;
  await tick();
  assert.equal(sent.length, 0, "closed documents must not submit queued mutations");
  let states = 0;
  connection.addEventListener("state", () => states++);
  connection.receive({ protocol: 1, event: "state", data: { count: 1 } });
  assert.equal(states, 0, "late state messages must not revive a closed document");
}

// Capture parameters at the call boundary, including false and zero.
{
  let sent;
  const connection = new HostConnection((message) => { sent = message; });
  const params = { pitch: 0, reverse: false, optional: undefined };
  const request = connection.request("preview.parameters", params);
  params.pitch = 12;
  await tick();
  assert.deepEqual(sent.params, { pitch: 0, reverse: false });
  connection.receive({ protocol: 1, id: sent.id, ok: true, result: 0 });
  assert.equal(await request, 0);
  assert.equal(connection.pending.size, 0);
  connection.close();
}

// Ignore malformed responses/events without losing a live request.
{
  let sent;
  const connection = new HostConnection((message) => { sent = message; });
  const request = connection.request("catalog.page");
  await tick();
  let states = 0;
  connection.addEventListener("state", () => states++);
  for (const data of [null, false, "bad", []])
    connection.receive({ protocol: 1, event: "state", data });
  connection.receive("{bad json");
  connection.receive({ protocol: 2, id: sent.id, ok: true });
  connection.receive({ protocol: 1, id: sent.id, ok: "false" });
  assert.equal(states, 0);
  assert.equal(connection.pending.size, 1, "malformed messages must not settle requests");
  connection.receive({ protocol: 1, event: "state", data: { count: 2 } });
  assert.equal(states, 1);
  connection.receive({ protocol: 1, id: sent.id, ok: false, error: "fixture failure" });
  await assert.rejects(request, /fixture failure/);
  connection.close();
}

// Browsing congestion must leave bounded room for Stop and Cancel.
{
  const sent = [];
  const connection = new HostConnection((message) => sent.push(message));
  const reads = Array.from({ length: 28 }, () => connection.request("catalog.page").catch(() => null));
  await assert.rejects(connection.request("catalog.page"), /排队/);
  const stop = connection.request("preview.stop");
  const cancel = connection.request("tasks.cancel", { task: "transfer" });
  await tick();
  for (const message of sent)
    connection.receive({ protocol: 1, id: message.id, ok: true, result: true });
  assert.equal(await stop, true);
  assert.equal(await cancel, true);
  await Promise.all(reads);
  assert.equal(connection.pending.size, 0);
  connection.close();
}

// Transport/serialization failures release capacity and report an error.
{
  const connection = new HostConnection(() => { throw new Error("offline"); });
  await assert.rejects(connection.request("catalog.page"), /offline/);
  assert.equal(connection.pending.size, 0);
  const cyclic = {}; cyclic.self = cyclic;
  await assert.rejects(connection.request("metadata.save", cyclic));
  await assert.rejects(connection.request("metadata.save", { text: "测".repeat(310000) }), /过大/);
  assert.equal(connection.pending.size, 0);
  connection.close();
}

// Two catalogs can reference the same file. A late response and a retained
// handler from the first visit must remain invalid when that catalog returns.
{
  const sent = [];
  const connection = new HostConnection((message) => sent.push(message));
  const state = (id, epoch) => ({ catalogScope: { id }, catalogEpoch: epoch, catalogTabs: [] });
  const publish = (id, epoch) => connection.receive({ protocol: 1, event: "state", data: state(id, epoch) });
  const ready = connection.request("session.ready");
  await tick();
  assert.equal(sent[0].catalogEpoch, undefined);
  publish("prs", 3);
  connection.receive({ protocol: 1, id: sent[0].id, ok: true, result: { protocol: 1, ...state("other", 2) } });
  connection.session = await ready;
  assert.equal(connection.session.catalogScope.id, "prs");
  const original = connection.bindCatalog();
  const pending = original.request("waveform.get", { path: "same.wav" });
  const cancelled = assert.rejects(pending, { name: "AbortError" });
  await tick();
  const stale = sent.at(-1);
  assert.deepEqual([stale.catalogId, stale.catalogEpoch], ["prs", 3]);
  const mutation = original.request("metadata.save");
  const notSent = assert.rejects(mutation, { name: "AbortError" });
  publish("soundminer", 4);
  publish("prs", 5);
  publish("soundminer", 4);
  publish("soundminer", 5);
  connection.receive({ protocol: 1, id: stale.id, ok: true, result: { path: "same.wav" } });
  await Promise.all([cancelled, notSent]);
  await assert.rejects(original.request("preview.play"), { name: "AbortError" });
  assert.equal(sent.length, 2);
  assert.deepEqual(connection.catalog, { id: "prs", epoch: 5 });
  const current = connection.bindCatalog().request("preview.stop");
  await tick();
  assert.deepEqual([sent.at(-1).catalogId, sent.at(-1).catalogEpoch], ["prs", 5]);
  connection.receive({ protocol: 1, id: sent.at(-1).id, ok: true, result: true });
  assert.equal(await current, true);
  connection.close();
}

// The native adapter also has asynchronous operations outside the RPC queue.
// Retiring a catalog stops cover polling and a pending Explorer path lookup.
{
  const calls = [];
  let message;
  const prepared = Promise.withResolvers(), lookup = Promise.withResolvers();
  const scope = { id: "one", kind: "soundminer", name: "One" };
  const state = (ordinary, epoch) => ({
    catalogScope: ordinary ? { id: "prs", kind: "prs", name: "PRS" } : scope, catalogEpoch: epoch,
  });
  globalThis.window = { reaper: {
    lifecycle: { ready: Promise.resolve({ protocol: 1, version: "fixture",
      runtime: { contract: 2, host: { maxMessageBytes: 1000000 } }, webRuntime: { contract: 1 } }) },
    events: { on: async (_, callback) => { message = callback; return () => {}; } },
    window: {
      setDawKeyboard() {}, setShortcutRouting() {}, setKeyboardCapture() {},
      getState: () => ({ dawKeyboard: false, shortcutRouting: false, keyboardCapture: true }),
    },
    fs: { stat() { throw new Error("unexpected cover read"); }, readFile() { throw new Error("unexpected cover read"); } },
    system: { revealInFileManager() { throw new Error("unexpected reveal"); } },
    host: { send(request) {
      calls.push(request.method);
      let result;
      if (request.method === "session.ready") result = { protocol: 1, ...state(false, 1), runtimePolicy: {
        protocol: 1, runtime_contracts: [2], web_contracts: [1], minimum_message_bytes: 900000,
      } };
      if (request.method === "artwork.prepare") { result = { pending: true }; prepared.resolve(); }
      if (request.method === "soundminer.sourceLocation") { lookup.resolve(); return; }
      message({ protocol: 1, id: request.id, ok: true, result });
    } },
  } };
  try {
    const connection = await connectHost();
    const view = connection.bindCatalog();
    const cover = assert.rejects(view.artworkUrl("same.png"), { name: "AbortError" });
    const reveal = assert.rejects(view.reveal("same.wav"), { name: "AbortError" });
    await Promise.all([prepared.promise, lookup.promise]);
    message({ protocol: 1, event: "state", data: state(true, 2) });
    message({ protocol: 1, event: "state", data: state(false, 3) });
    await Promise.all([cover, reveal]);
    assert.deepEqual(calls, ["session.ready", "artwork.prepare", "soundminer.sourceLocation"]);
    connection.close();
  } finally {
    delete globalThis.window;
  }
}

console.log("Host connection passed: close/send races, immutable parameters, message validation, stop/cancel capacity, catalog epochs and native artwork/reveal cancellation");
