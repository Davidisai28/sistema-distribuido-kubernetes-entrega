import { observeGalera, observeRequest, recordCacheRead, shutdownTelemetry } from "./telemetry.js";
import { createServer } from "node:http";
import { mongo, pool, redis, required } from "./clients.js";
import { brokerConfigured, createEventPublisher } from "./broker.js";
import { CATALOG_CHANGED, CATALOG_REFRESH, REVIEW_CREATED, event, productsCacheKey,
  refreshLeaseKey, reviewId, selectProducts } from "./events.js";

const port = Number(process.env.PORT || 8080);
const probeTimeout = 1500;
const apiPrefix = process.env.API_PREFIX || "";
const publisher = brokerConfigured() ? createEventPublisher() : null;

const optionalCache = async (operation) => {
  if (redis.isReady === false) {
    return { ok: false, value: null };
  }

  let timer;

  try {
    const value = await Promise.race([
      operation(),
      new Promise((_, reject) => {
        timer = setTimeout(
          () => reject(new Error("Redis cache timeout")),
          1200,
        );
      }),
    ]);

    return { ok: true, value };
  } catch {
    return { ok: false, value: null };
  } finally {
    clearTimeout(timer);
  }
};

class HttpError extends Error {
  constructor(statusCode, message, trace) {
    super(message);
    this.statusCode = statusCode;
    this.trace = trace;
  }
}

const readJsonBody = async (request) => {
  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > 16_384) {
      throw new HttpError(413, "Request body is too large");
    }
    chunks.push(chunk);
  }

  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new HttpError(400, "Request body must be valid JSON");
  }
};

const sendJson = (response, statusCode, payload, trace = [], headers = {}) => {
  response.writeHead(statusCode, {
    "content-type": "application/json; charset=utf-8",
    ...(process.env.API_PREFIX ? {} : { "x-request-trace": trace.join(" -> ") }),
    ...headers,
  });
  response.end(JSON.stringify(payload));
};

const start = async () => {
  void redis.connect().catch((error) => {
    console.warn("Redis unavailable at startup:", error.message);
  });
  observeGalera(pool);
  const reviews = mongo.db(required("MONGO_DB")).collection("product_reviews");
  let productsQuery;
  const readProducts = () => {
    productsQuery ??= pool.execute(selectProducts).then(([products]) => products)
      .finally(() => { productsQuery = undefined; });
    return productsQuery;
  };
  let draining = false;
  let readiness;
  const checkReadiness = () => {
    if (!readiness) {
      readiness = Promise.allSettled([
        pool.query({ sql: "SELECT 1", timeout: probeTimeout }),
        ...(publisher ? [] : [mongo.db().command({ ping: 1 }, { timeoutMS: probeTimeout })]),
      ]).finally(() => { readiness = undefined; });
    }
    return readiness;
  };

  const server = createServer((request, response) => {
    const trace = [
      request.headers["x-presentation-lb"] || "presentation-lb-unknown",
      request.headers["x-web-node"] || "web-node-unknown",
      request.headers["x-application-lb"] || "application-lb-unknown",
      process.env.APPLICATION_NODE || "app-node-unknown",
    ];
    void (async () => {
      const urlPath = new URL(request.url, "http://localhost").pathname;
      const pathname = apiPrefix && (urlPath === apiPrefix || urlPath.startsWith(`${apiPrefix}/`))
        ? urlPath.slice(apiPrefix.length) || "/"
        : urlPath;
      observeRequest(request, response, pathname);

      if (request.method === "GET" && pathname === "/healthz") {
        sendJson(response, 200, { status: "ok" });
        return;
      }

      if (request.method === "GET" && pathname === "/readyz") {
        let timer;
        try {
          const ready = !draining && await Promise.race([
            checkReadiness().then((checks) => checks.every((check) => check.status === "fulfilled")),
            new Promise((resolve) => { timer = setTimeout(resolve, probeTimeout, false); }),
          ]);
          sendJson(response, ready && !draining ? 200 : 503, {
            status: ready && !draining ? "ok" : "unavailable",
          });
        } finally {
          clearTimeout(timer);
        }
        return;
      }

      if (request.method === "GET" && pathname === "/health") {
        await Promise.all([
          pool.query("SELECT 1"),
          mongo.db().command({ ping: 1 }),
        ]);
        const cache = await optionalCache(() => redis.ping());
        sendJson(
          response,
          200,
          {
            status: cache.ok ? "ok" : "degraded",
            redis: cache.ok ? "ok" : "unavailable",
          },
          [...trace, "galera (VIP)", "mongodb",
            cache.ok ? "redis" : "redis (unavailable)"],
        );
        return;
      }

      if (request.method === "GET" && pathname === "/") {
        sendJson(response, 200, {
          service: "store-catalog-api",
          products: "/products/cheapest",
          reviews: "/products/{sku}/reviews",
        }, trace);
        return;
      }

      if (request.method === "GET" && pathname === "/products/cheapest") {
        const cache = await optionalCache(
          () => redis.get(productsCacheKey)
        );

        recordCacheRead(cache.ok ? (cache.value ? "hit" : "miss") : "unavailable");
        if (cache.ok && cache.value) {
          trace.push("redis (cache hit)");
          sendJson(response, 200, JSON.parse(cache.value), trace);
          return;
        }

        trace.push(
          cache.ok ? "redis (cache miss)" : "redis (unavailable)"
        );
        if (publisher && cache.ok) {
          const lease = await optionalCache(() => redis.set(refreshLeaseKey, "queued", { NX: true, EX: 10 }));
          if (lease.ok) {
            if (lease.value) {
              await publisher.send(event(CATALOG_REFRESH, { scope: "products.cheapest" }));
            }
            sendJson(response, 503, { status: "warming" },
              [...trace, "catalog refresh requested"], { "retry-after": "1", "cache-control": "no-store" });
            return;
          }
        }
        trace.push("galera (VIP)");

        const products = await readProducts();

        const escritura = publisher ? { ok: false } : await optionalCache(
          () => redis.set(productsCacheKey, JSON.stringify(products), { EX: 60 }));

        trace.push(
          escritura.ok ? "redis (cache write)" : "redis (cache skipped)"
        );

        sendJson(response, 200, products, trace);
        return;
      }

      if (request.method === "POST" && pathname === "/cache/clear") {
        if (publisher) {
          const change = event(CATALOG_CHANGED, { scope: "products.cheapest" });
          await publisher.send(change);
          sendJson(response, 202, { id: change.id, status: "accepted" }, [...trace, "rabbitmq"]);
          return;
        }
        const removed = await redis.del(productsCacheKey);
        sendJson(
          response,
          200,
          { cacheKey: productsCacheKey, cacheEntryRemoved: removed === 1 },
          [...trace, "redis (delete catalog cache)"],
        );
        return;
      }

      const reviewStatus = pathname.match(/^\/products\/([A-Za-z0-9-]{1,32})\/reviews\/([a-f0-9]{64})$/);
      if (reviewStatus && request.method === "GET" && publisher) {
        const [, sku, id] = reviewStatus;
        const review = await reviews.findOne({ _id: id, sku }, {
          projection: { _id: 1 }, readConcern: { level: "majority" }, timeoutMS: 5000,
        });
        sendJson(response, review ? 200 : 404, { id, status: review ? "processed" : "not_found" },
          [...trace, "mongodb"], { "cache-control": "no-store" });
        return;
      }

      const reviewMatch = pathname.match(/^\/products\/([A-Za-z0-9-]+)\/reviews$/);
      if (reviewMatch && request.method === "GET") {
        const productSku = reviewMatch[1];
        const productReviews = await reviews
          .find({ sku: productSku })
          .sort({ createdAt: -1 })
          .limit(50)
          .project({ _id: 0, reviewer: 1, rating: 1, comment: 1, createdAt: 1 })
          .toArray();
        sendJson(response, 200, { sku: productSku, reviews: productReviews }, [...trace, "mongodb"]);
        return;
      }

      if (reviewMatch && request.method === "POST") {
        if (!request.headers["content-type"]?.includes("application/json")) {
          throw new HttpError(415, "Content-Type must be application/json");
        }
        const body = await readJsonBody(request);
        if (body === null || typeof body !== "object" || Array.isArray(body)) {
          throw new HttpError(400, "Request body must be a JSON object");
        }
        const reviewer = typeof body.reviewer === "string" ? body.reviewer.trim() : "";
        const comment = typeof body.comment === "string" ? body.comment.trim() : "";
        if (
          reviewer.length < 1 ||
          reviewer.length > 80 ||
          !Number.isInteger(body.rating) ||
          body.rating < 1 ||
          body.rating > 5 ||
          comment.length < 1 ||
          comment.length > 1000
        ) {
          throw new HttpError(400, "Provide reviewer, rating (1-5), and comment within the allowed lengths");
        }
        trace.push("galera (VIP: product lookup)");
        const [matches] = await pool.execute("SELECT 1 FROM products WHERE sku = ? LIMIT 1", [
          reviewMatch[1],
        ]);
        if (matches.length === 0) {
          throw new HttpError(404, "Product not found", trace);
        }
        const review = {
          sku: reviewMatch[1],
          reviewer,
          rating: body.rating,
          comment,
          createdAt: new Date(),
        };
        if (publisher) {
          const key = request.headers["idempotency-key"];
          if (typeof key !== "string" || !/^[A-Za-z0-9._:-]{1,128}$/.test(key)) {
            throw new HttpError(400, "Provide a valid Idempotency-Key header");
          }
          if (review.sku.length > 32) throw new HttpError(400, "Invalid product SKU");
          const id = reviewId(review.sku, key);
          const location = `${apiPrefix}/products/${review.sku}/reviews/${id}`;
          await publisher.send(event(REVIEW_CREATED, { sku: review.sku, reviewer, rating: body.rating, comment }, id));
          sendJson(response, 202, { id, status: "accepted" }, [...trace, "rabbitmq"], { location });
          return;
        }
        const result = await reviews.insertOne(review);
        sendJson(response, 201, { id: result.insertedId.toString(), ...review }, [...trace, "mongodb (insert review)"]);
        return;
      }

      sendJson(response, 404, { error: "Not found" }, trace);
    })().catch((error) => {
      if (!(error instanceof HttpError)) {
        console.error("Request failed:", error);
      }
      if (response.headersSent) {
        response.destroy();
        return;
      }
      sendJson(
        response,
        error instanceof HttpError ? error.statusCode : 503,
        { error: error instanceof HttpError ? error.message : "Service temporarily unavailable" },
        error instanceof HttpError && error.trace ? error.trace : trace,
      );
    });
  });

  server.listen(port, "0.0.0.0", () => {
    console.log(`Store catalog API listening on port ${port}`);
  });

  const shutdown = () => {
    if (draining) return;
    draining = true;
    setTimeout(() => process.exit(1), 10_000).unref();
    server.close(() => {
      void Promise.allSettled([pool.end(), mongo.close(), redis.close(), publisher?.close()]).then(shutdownTelemetry).catch(() => {}).finally(() => process.exit(0));
    });
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
};

start().catch((error) => {
  console.error("Application startup failed:", error);
  process.exitCode = 1;
});
