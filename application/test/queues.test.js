import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import test from "node:test";
import { confirmedPublisher, createEventPublisher, declareTopology, exchange, retryDelays, routes } from "../broker.js";
import { CATALOG_CHANGED, CATALOG_REFRESH, REVIEW_CREATED, event, productsCacheKey, refreshLeaseKey, reviewId } from "../events.js";
import { handlers, processDelivery } from "../worker/handlers.js";

const review = event(REVIEW_CREATED, {
  sku: "ST-001", reviewer: "Ada", rating: 5, comment: "Useful",
}, reviewId("ST-001", "request-1"));
const payload = (message = review, attempt = 0) => ({
  content: Buffer.from(JSON.stringify(message)), properties: { headers: { "retry-attempt": attempt } },
});

test("declares durable quorum queues, delayed retry routing and one catalog consumer", async () => {
  const queues = new Map();
  const bindings = [];
  await declareTopology({
    assertExchange: async () => {},
    assertQueue: async (name, args) => queues.set(name, args),
    bindQueue: async (...binding) => bindings.push(binding),
  });
  assert.equal(queues.size, 13);
  for (const options of queues.values()) {
    assert.equal(options.durable, true);
    assert.equal(options.arguments["x-queue-type"], "quorum");
  }
  assert.equal(queues.get("catalog.events").arguments["x-single-active-consumer"], true);
  assert.equal(queues.get("reviews.created").arguments["x-dead-letter-routing-key"], "reviews.dlq");
  for (const [attempt, ttl] of retryDelays.entries()) {
    const retry = queues.get(`reviews.created.retry.${attempt + 1}`).arguments;
    assert.equal(retry["x-message-ttl"], ttl);
    assert.equal(retry["x-dead-letter-exchange"], exchange);
    assert.equal(retry["x-dead-letter-strategy"], "at-least-once");
  }
  assert.ok(bindings.some(([queue, target, key]) =>
    queue === "catalog.events" && target === exchange && key === CATALOG_REFRESH));
});

test("publication waits for a positive confirm and uses persistent mandatory routing", async () => {
  const channel = new EventEmitter();
  let callback;
  channel.publish = (target, key, content, properties, confirm) => {
    assert.equal(target, exchange);
    assert.equal(key, REVIEW_CREATED);
    assert.equal(JSON.parse(content).id, review.id);
    assert.ok(properties.mandatory && properties.persistent);
    callback = confirm;
  };
  let accepted = false;
  const result = confirmedPublisher(channel)(exchange, REVIEW_CREATED, payload().content)
    .then(() => { accepted = true; });
  await Promise.resolve();
  assert.equal(accepted, false);
  callback(null);
  await result;
  assert.equal(accepted, true);
});

test("unroutable, nacked, disconnected and unconfirmed publications reject", async () => {
  const channel = new EventEmitter();
  const send = confirmedPublisher(channel, 20);
  channel.publish = (_target, _key, _content, properties, confirm) => {
    channel.emit("return", { properties });
    confirm(null);
  };
  await assert.rejects(send(exchange, REVIEW_CREATED, payload().content), /not routed/);
  channel.publish = (_target, _key, _content, _properties, confirm) => confirm(new Error("nack"));
  await assert.rejects(send(exchange, REVIEW_CREATED, payload().content), /nack/);
  channel.publish = () => channel.emit("close");
  await assert.rejects(send(exchange, REVIEW_CREATED, payload().content), /closed/);
  channel.publish = () => {};
  await assert.rejects(send(exchange, REVIEW_CREATED, payload().content), /timed out/);
});

test("publisher retries connection setup on the next publication", async () => {
  let attempts = 0;
  const sent = [];
  const connection = new EventEmitter();
  connection.close = async () => connection.emit("close");
  const publisher = createEventPublisher(async () => {
    attempts += 1;
    if (attempts === 1) throw new Error("offline");
    return { connection, channel: new EventEmitter(), publish: async (...args) => sent.push(args) };
  });
  await assert.rejects(publisher.send(review), /offline/);
  await publisher.send(review);
  assert.equal(sent[0][3].messageId, review.id);
  connection.emit("close");
  await publisher.send(review);
  assert.equal(attempts, 3);
  await publisher.close();
});

function delivery(message, handle, publish = async () => {}, observeDelivery) {
  const actions = [];
  const channel = {
    ack: () => actions.push("ack"),
    nack: (_message, all, requeue) => actions.push([all, requeue]),
  };
  const done = processDelivery({
    channel, message, route: routes[0], handle, publish, observeDelivery, report: () => {},
  });
  return { actions, done };
}

test("records the creation timestamp before handling a valid delivery", async () => {
  const observed = [];
  const handle = {
    [review.type]: async () => assert.deepEqual(observed, [review.createdAt]),
  };
  const observe = (createdAt) => observed.push(createdAt);
  assert.equal(await delivery(payload(review), handle, undefined, observe).done, "ack");
  assert.equal(await delivery(payload({ ...review, createdAt: "invalid" }), handle, undefined, observe).done, "dead_letter");
  assert.deepEqual(observed, [review.createdAt]);
});

test("a confirmed publication can be consumed twice without writing two reviews", async () => {
  const documents = new Map();
  const reviews = {
    updateOne: async ({ _id }, { $setOnInsert }, options) => {
      assert.equal(options.writeConcern.w, "majority");
      if (!documents.has(_id)) documents.set(_id, $setOnInsert);
    },
  };
  const handle = handlers({ reviews });
  const channel = new EventEmitter();
  let queued;
  channel.publish = (_target, _key, content, properties, confirm) => {
    queued = { content, properties };
    confirm(null);
  };
  const connection = new EventEmitter();
  connection.close = async () => {};
  const publisher = createEventPublisher(async () => ({ connection, channel, publish: confirmedPublisher(channel) }));
  await publisher.send(review);
  const first = delivery(queued, handle);
  assert.deepEqual(first.actions, []);
  await first.done;
  const duplicate = delivery(payload({ ...review, data: { ...review.data, comment: "Different" } }), handle);
  await duplicate.done;
  assert.deepEqual(first.actions, ["ack"]);
  assert.deepEqual(duplicate.actions, ["ack"]);
  assert.equal(documents.size, 1);
  assert.equal(documents.get(review.id).comment, "Useful");
  assert.equal(reviewId("ST-001", "request-1"), review.id);
  await publisher.close();
});

test("transient failures schedule bounded backoff before ack; failed retry publication remains unacked", async () => {
  const handle = { [REVIEW_CREATED]: async () => { throw new Error("Mongo offline"); } };
  const first = delivery(payload(), handle, async (target, key, content, options) => {
    assert.deepEqual(first.actions, []);
    assert.equal(target, "");
    assert.equal(key, "reviews.created.retry.1");
    assert.equal(JSON.parse(content).id, review.id);
    assert.equal(options.headers["retry-attempt"], 1);
  });
  await first.done;
  assert.deepEqual(first.actions, ["ack"]);

  const offline = delivery(payload(), handle, async () => { throw new Error("RabbitMQ offline"); });
  await assert.rejects(offline.done, /RabbitMQ offline/);
  assert.deepEqual(offline.actions, []);

  const exhausted = delivery(payload(review, retryDelays.length), handle);
  await exhausted.done;
  assert.deepEqual(exhausted.actions, [[false, false]]);
});

test("invalid messages are nacked without requeue for dead-lettering", async () => {
  const result = delivery(payload({ ...review, version: 100 }), {
    [REVIEW_CREATED]: async () => assert.fail("Invalid message was processed"),
  });
  await result.done;
  assert.deepEqual(result.actions, [[false, false]]);
});

test("duplicate refresh skips SQL and catalog changes invalidate only catalog keys", async () => {
  const cache = new Map([["unrelated", "value"], [refreshLeaseKey, "lease"]]);
  let queries = 0;
  const redis = {
    exists: async (key) => cache.has(key),
    set: async (key, value) => cache.set(key, value),
    del: async (keys) => keys.forEach((key) => cache.delete(key)),
  };
  const pool = { execute: async () => { queries += 1; return [[{ sku: "ST-001" }]]; } };
  const handle = handlers({ redis, pool });
  await handle[CATALOG_REFRESH]();
  await handle[CATALOG_REFRESH]();
  assert.equal(queries, 1);
  assert.deepEqual(JSON.parse(cache.get(productsCacheKey)), [{ sku: "ST-001" }]);
  await handle[CATALOG_CHANGED]();
  assert.deepEqual([...cache.keys()], ["unrelated"]);
  await handle[CATALOG_REFRESH]();
  assert.equal(queries, 2);
});
