import { createHash, randomUUID } from "node:crypto";

export const REVIEW_CREATED = "reviews.created";
export const CATALOG_CHANGED = "catalog.changed";
export const CATALOG_REFRESH = "catalog.refresh";
export const productsCacheKey = "store:products:cheapest";
export const refreshLeaseKey = `${productsCacheKey}:refresh`;
export const selectProducts = "SELECT id, sku, name, description, price FROM products ORDER BY price ASC, id ASC LIMIT 10";
export const reviewId = (sku, key) => createHash("sha256").update(JSON.stringify([sku, key])).digest("hex");

export function event(type, data, id = randomUUID()) {
  return { version: 1, id, type, createdAt: new Date().toISOString(), data };
}

const matches = (value, pattern) => typeof value === "string" && pattern.test(value);
const boundedText = (value, max) => typeof value === "string" && value.length > 0 && value.length <= max;

export function decodeEvent(content, types) {
  const message = JSON.parse(content);
  if (!message || message.version !== 1 || !types.includes(message.type) ||
      !boundedText(message.id, 128) || typeof message.createdAt !== "string" ||
      !Number.isFinite(Date.parse(message.createdAt)) || !message.data) {
    throw new Error("Invalid event envelope");
  }
  const { data } = message;
  if (message.type === REVIEW_CREATED) {
    if (!matches(message.id, /^[a-f0-9]{64}$/) || !matches(data.sku, /^[A-Za-z0-9-]{1,32}$/) ||
        !boundedText(data.reviewer, 80) || !boundedText(data.comment, 1000) ||
        !Number.isInteger(data.rating) || data.rating < 1 || data.rating > 5) {
      throw new Error("Invalid review event");
    }
  } else if (data.scope !== "products.cheapest") {
    throw new Error("Invalid catalog scope");
  }
  return message;
}
