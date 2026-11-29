import { consumeWithTrace, logEvent, recordMessageAge, shutdownTelemetry } from "../telemetry.js";
import { createServer } from "node:http";
import { openBroker, routes } from "../broker.js";
import { mongo, pool, redis, required } from "../clients.js";
import { handlers, processDelivery } from "./handlers.js";

let stopping = false;
let ready = false;
let broker;
const subscriptions = [];
const inFlight = new Set();
const server = createServer((request, response) => {
  const healthy = request.url === "/healthz" || (request.url === "/readyz" && ready);
  response.writeHead(healthy ? 200 : 503).end();
});
server.listen(Number(process.env.WORKER_PORT || 8081), "0.0.0.0");

async function shutdown(code) {
  if (stopping) return;
  stopping = true;
  ready = false;
  setTimeout(() => process.exit(1), 12000).unref();
  await Promise.allSettled(subscriptions.map(({ channel, consumerTag }) => channel.cancel(consumerTag)));
  await Promise.allSettled(inFlight);
  await Promise.allSettled([broker?.connection.close(), mongo.close(), pool.end(),
    Promise.resolve().then(() => redis.destroy())]);
  await shutdownTelemetry().catch((error) => logEvent("error", "Telemetry shutdown failed", { error_type: error.name }));
  server.close(() => process.exit(code));
}

function fail(error) {
  if (!stopping) console.error("Worker stopped:", error.message);
  void shutdown(1);
}

async function start() {
  void redis.connect().catch((error) => console.error("Worker Redis:", error.message));
  broker = await openBroker();
  broker.connection.once("close", () => fail(new Error("RabbitMQ connection closed")));
  broker.channel.once("close", () => fail(new Error("RabbitMQ confirmation channel closed")));
  const handle = handlers({ reviews: mongo.db(required("MONGO_DB")).collection("product_reviews"), redis, pool });
  for (const route of routes) {
    const channel = await broker.connection.createChannel();
    channel.on("error", fail);
    channel.once("close", () => fail(new Error(`Consumer channel closed for ${route.queue}`)));
    await channel.prefetch(1);
    const { consumerTag } = await channel.consume(route.queue, (message) => {
      if (!message) {
        fail(new Error(`Consumer cancelled for ${route.queue}`));
        return;
      }
      const receivedAt = Date.now();
      const delivery = consumeWithTrace(route.queue, message.properties.headers, () =>
        processDelivery({ channel, message, route, publish: broker.publish, handle,
          observeDelivery: (createdAt) => recordMessageAge(route.queue, createdAt, receivedAt),
          report: () => logEvent("error", "Delivery processing failed", { queue: route.queue }),
        }));
      inFlight.add(delivery);
      void delivery.catch(fail).finally(() => inFlight.delete(delivery));
    }, { noAck: false });
    subscriptions.push({ channel, consumerTag });
  }
  ready = true;
}

for (const signal of ["SIGTERM", "SIGINT"]) process.on(signal, () => void shutdown(0));
start().catch(fail);
