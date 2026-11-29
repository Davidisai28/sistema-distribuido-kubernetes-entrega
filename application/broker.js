import amqp from "amqplib";
import { publishWithTrace } from "./telemetry.js";
import { randomUUID } from "node:crypto";
import { CATALOG_CHANGED, CATALOG_REFRESH, REVIEW_CREATED } from "./events.js";

export const exchange = "parcial3.events";
export const deadExchange = "parcial3.dead";
export const retryDelays = [5000, 30000, 120000];
export const routes = [
  { queue: "reviews.created", types: [REVIEW_CREATED], dlq: "reviews.dlq" },
  { queue: "catalog.events", types: [CATALOG_CHANGED, CATALOG_REFRESH], dlq: "catalog.dlq", singleConsumer: true },
];

export async function declareTopology(channel) {
  await channel.assertExchange(exchange, "topic", { durable: true });
  await channel.assertExchange(deadExchange, "direct", { durable: true });
  const quorum = { "x-queue-type": "quorum", "x-overflow": "reject-publish", "x-max-length": 10000 };
  for (const { queue, types, dlq, singleConsumer } of routes) {
    await channel.assertQueue(dlq, { durable: true, arguments: quorum });
    await channel.bindQueue(dlq, deadExchange, dlq);
    const deadLetter = (target, key) => ({
      ...quorum,
      "x-dead-letter-exchange": target,
      "x-dead-letter-routing-key": key,
      "x-dead-letter-strategy": "at-least-once",
    });
    await channel.assertQueue(queue, {
      durable: true,
      arguments: {
        ...deadLetter(deadExchange, dlq),
        "x-delivery-limit": 20,
        ...(singleConsumer && { "x-single-active-consumer": true }),
      },
    });
    for (const type of types) {
      await channel.bindQueue(queue, exchange, type);
      for (const [attempt, ttl] of retryDelays.entries()) {
        await channel.assertQueue(retryQueue(type, attempt), {
          durable: true,
          arguments: { ...deadLetter(exchange, type), "x-message-ttl": ttl },
        });
      }
    }
  }
}

export const retryQueue = (type, attempt) => `${type}.retry.${attempt + 1}`;

export function confirmedPublisher(channel, timeout = 5000) {
  const pending = new Map();
  channel.on("return", (message) => pending.get(message.properties.correlationId)?.(new Error("Event was not routed")));
  channel.on("close", () => {
    for (const settle of pending.values()) settle(new Error("Publisher channel closed"));
  });

  return (target, key, content, options = {}) => publishWithTrace(
    target || key, options.type ?? key, options.headers, (headers) => new Promise((resolve, reject) => {
    if (pending.size >= 512) {
      reject(new Error("Too many unconfirmed events"));
      return;
    }
    const correlationId = randomUUID();
    const settle = (error) => {
      clearTimeout(timer);
      pending.delete(correlationId);
      if (error) reject(error);
      else resolve();
    };
    const timer = setTimeout(() => settle(new Error("Publisher confirmation timed out")), timeout);
    pending.set(correlationId, settle);
    try {
      channel.publish(target, key, content, {
        ...options, headers, correlationId, mandatory: true, persistent: true, contentType: "application/json",
      }, settle);
    } catch (error) {
      settle(error);
    }
  }));
}

export const brokerConfigured = () => Boolean(process.env.AMQP_URL || process.env.AMQP_HOST);

export async function openBroker(connect = amqp.connect) {
  const endpoint = process.env.AMQP_URL || {
    hostname: process.env.AMQP_HOST, username: process.env.AMQP_USER,
    password: process.env.AMQP_PASSWORD, heartbeat: 15,
  };
  const connection = await connect(endpoint, { timeout: 5000 });
  connection.on("error", (error) => console.error("RabbitMQ connection:", error.message));
  try {
    const channel = await connection.createConfirmChannel();
    channel.on("error", (error) => console.error("RabbitMQ publisher:", error.message));
    await declareTopology(channel);
    return { connection, channel, publish: confirmedPublisher(channel) };
  } catch (error) {
    await connection.close().catch(() => {});
    throw error;
  }
}

export function createEventPublisher(open = openBroker) {
  let session;
  let closed = false;
  return {
    async send(message) {
      if (closed) throw new Error("Publisher is shutting down");
      session ??= open().then((broker) => {
        const reset = () => { session = undefined; };
        broker.connection.once("close", reset);
        broker.channel.once("close", () => void broker.connection.close().catch(() => {}));
        return broker;
      }).catch((error) => {
        session = undefined;
        throw error;
      });
      const broker = await session;
      await broker.publish(exchange, message.type, Buffer.from(JSON.stringify(message)), {
        messageId: message.id, type: message.type, timestamp: Math.floor(Date.parse(message.createdAt) / 1000),
      });
    },
    async close() {
      closed = true;
      if (session) await (await session).connection.close();
    },
  };
}
