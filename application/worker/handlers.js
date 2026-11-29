import { CATALOG_CHANGED, CATALOG_REFRESH, REVIEW_CREATED, decodeEvent,
  productsCacheKey, refreshLeaseKey, selectProducts } from "../events.js";
import { retryDelays, retryQueue } from "../broker.js";

export function handlers({ reviews, redis, pool }) {
  return {
    [REVIEW_CREATED]: async ({ id, data, createdAt }) => {
      try {
        await reviews.updateOne({ _id: id }, { $setOnInsert: {
          sku: data.sku, reviewer: data.reviewer, rating: data.rating, comment: data.comment,
          createdAt: new Date(createdAt),
        } }, { upsert: true, writeConcern: { w: "majority" }, timeoutMS: 8000 });
      } catch (error) {
        if (error.code !== 11000 || !await reviews.findOne({ _id: id }, {
          readConcern: { level: "majority" }, timeoutMS: 5000,
        })) {
          throw error;
        }
      }
    },
    [CATALOG_CHANGED]: async () => {
      await redis.del([productsCacheKey, refreshLeaseKey]);
    },
    [CATALOG_REFRESH]: async () => {
      if (await redis.exists(productsCacheKey)) return;
      const [products] = await pool.execute({ sql: selectProducts, timeout: 5000 });
      await redis.set(productsCacheKey, JSON.stringify(products), { EX: 60 });
    },
  };
}

export async function processDelivery({ channel, message, route, publish, handle, report = console.error, observeDelivery = () => {} }) {
  let event;
  try {
    event = decodeEvent(message.content, route.types);
  } catch (error) {
    report(`Invalid message on ${route.queue}: ${error.message}`);
    channel.nack(message, false, false);
    return "dead_letter";
  }

  observeDelivery(event.createdAt);
  try {
    await handle[event.type](event);
  } catch (error) {
    const attempt = message.properties.headers?.["retry-attempt"] ?? 0;
    report(`Failed ${event.type} ${event.id} (attempt ${attempt}): ${error.message}`);
    if (!Number.isInteger(attempt) || attempt < 0 || attempt >= retryDelays.length) {
      channel.nack(message, false, false);
      return "dead_letter";
    }
    await publish("", retryQueue(event.type, attempt), message.content, {
      messageId: event.id, type: event.type, timestamp: Math.floor(Date.parse(event.createdAt) / 1000),
      headers: { "retry-attempt": attempt + 1 },
    });
    channel.ack(message);
    return "retry";
  }
  channel.ack(message);
  return "ack";
}
