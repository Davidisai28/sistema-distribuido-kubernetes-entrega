import { setTimeout as delay } from "node:timers/promises";

const { RABBITMQ_ADMIN_USER, RABBITMQ_ADMIN_PASSWORD, AMQP_USER, AMQP_PASSWORD } = process.env;
if (!RABBITMQ_ADMIN_USER || !RABBITMQ_ADMIN_PASSWORD || !AMQP_PASSWORD ||
    AMQP_USER !== "catalog-workload" || AMQP_USER === RABBITMQ_ADMIN_USER) {
  throw new Error("Dedicated RabbitMQ credentials are required");
}
const endpoint = "http://rabbitmq:15672/api";
const authorization = `Basic ${Buffer.from(`${RABBITMQ_ADMIN_USER}:${RABBITMQ_ADMIN_PASSWORD}`).toString("base64")}`;

async function put(path, body) {
  const response = await fetch(`${endpoint}/${path}`, {
    method: "PUT",
    headers: { authorization, "content-type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(3000),
  });
  if (!response.ok) throw new Error(`RabbitMQ management responded ${response.status}`);
}

const resources = "(?:parcial3[.](?:events|dead)|reviews[.](?:created|dlq)|catalog[.](?:events|dlq)|(?:reviews[.]created|catalog[.](?:changed|refresh))[.]retry[.][1-3])";
for (let attempt = 1; ; attempt += 1) {
  try {
    await put(`users/${AMQP_USER}`, { password: AMQP_PASSWORD, tags: "" });
    await put(`permissions/%2F/${AMQP_USER}`, {
      configure: `^${resources}$`,
      write: `^(?:${resources}|amq[.]default)$`,
      read: `^${resources}$`,
    });
    break;
  } catch (error) {
    if (attempt === 30) throw error;
    await delay(3000);
  }
}
