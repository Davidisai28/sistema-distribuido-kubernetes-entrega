import assert from "node:assert/strict";
import { once } from "node:events";
import { Server } from "node:http";
import { registerHooks } from "node:module";
import { performance } from "node:perf_hooks";
import test from "node:test";
import { CATALOG_REFRESH, productsCacheKey, refreshLeaseKey, selectProducts } from "../events.js";
import { handlers } from "../worker/handlers.js";

test("concurrent cold requests get 503, then one worker query warms the HTTP route", async (t) => {
  const cache = new Map();
  const events = [];
  const products = [{ sku: "ST-001", price: "2.00" }];
  let queries = 0;
  const redis = {
    connect: async () => {},
    exists: async (key) => Number(cache.has(key)),
    get: async (key) => cache.get(key) ?? null,
    set: async (key, value, options) => {
      if (options.NX && cache.has(key)) return null;
      if (key === refreshLeaseKey) assert.deepEqual(options, { NX: true, EX: 10 });
      if (key === productsCacheKey) assert.equal(options.EX, 60);
      cache.set(key, value);
      return "OK";
    },
  };
  const pool = {
    execute: async (query) => {
      assert.equal(query.sql, selectProducts);
      queries += 1;
      return [products];
    },
  };
  const dependencies = {
    redis, pool,
    mongo: { db: () => ({ collection: () => ({}) }) },
    required: () => "catalog",
    publisher: { send: async (message) => { events.push(message); } },
  };
  globalThis.catalogWarmupFixture = dependencies;
  t.after(() => { delete globalThis.catalogWarmupFixture; });
  const stub = "data:text/javascript,";
  const modules = new Map([
    ["clients.js", "export const { redis, pool, mongo, required } = globalThis.catalogWarmupFixture;"],
    ["broker.js", "export const brokerConfigured = () => true; export const createEventPublisher = () => globalThis.catalogWarmupFixture.publisher;"],
    ["telemetry.js", "export const observeGalera = () => {}; export const observeRequest = observeGalera; export const recordCacheRead = observeGalera; export const shutdownTelemetry = observeGalera;"],
  ]);
  const entry = new URL("../index.js", import.meta.url).href;
  const hook = registerHooks({
    resolve(specifier, context, next) {
      const source = context.parentURL === entry && modules.get(specifier.slice(2));
      return source ? next(stub + encodeURIComponent(source), context) : next(specifier, context);
    },
  });

  // Capture the real entry point's listener, binding only to an ephemeral loopback port.
  const originalListen = Server.prototype.listen;
  let server;
  const capture = t.mock.method(Server.prototype, "listen", function (_port, _host, callback) {
    server = this;
    return originalListen.call(this, 0, "127.0.0.1", callback);
  });
  const signals = ["SIGINT", "SIGTERM"];
  const originalListeners = signals.map((signal) => process.listeners(signal));
  t.after(async () => {
    for (const [index, signal] of signals.entries()) {
      for (const listener of process.listeners(signal)) {
        if (!originalListeners[index].includes(listener)) process.removeListener(signal, listener);
      }
    }
    if (server?.listening) await new Promise((resolve, reject) =>
      server.close((error) => error ? reject(error) : resolve()));
  });
  try {
    await import(entry);
    if (!server.listening) await once(server, "listening");
  } finally {
    capture.mock.restore();
    hook.deregister();
  }

  const origin = `http://127.0.0.1:${server.address().port}`;
  const request = async () => {
    const response = await fetch(`${origin}/products/cheapest`);
    return { status: response.status, retryAfter: response.headers.get("retry-after"), body: await response.json() };
  };
  const started = performance.now();
  const cold = await Promise.all(Array.from({ length: 8 }, request));
  for (const response of cold) {
    assert.deepEqual(response, { status: 503, retryAfter: "1", body: { status: "warming" } });
  }
  assert.equal(events.length, 1);
  assert.equal(events[0].type, CATALOG_REFRESH);
  assert.equal(queries, 0);
  const refresh = handlers({ redis, pool })[CATALOG_REFRESH];
  const processing = performance.now();
  await refresh(events[0]);
  const workerMs = performance.now() - processing;
  await refresh(events[0]);
  assert.deepEqual(await request(), { status: 200, retryAfter: null, body: products });
  assert.equal(queries, 1);
  t.diagnostic(`8 cold requests, 1 publication, 1 SQL call; fixture recovery ${(performance.now() - started).toFixed(1)} ms; worker ${workerMs.toFixed(1)} ms`);
});
