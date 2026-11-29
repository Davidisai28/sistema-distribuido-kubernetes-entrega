import { context, metrics, propagation, SpanKind, SpanStatusCode, trace } from "@opentelemetry/api";

const tracer = trace.getTracer("parcial3");
const meter = metrics.getMeter("parcial3");
const requests = meter.createCounter("catalog_http_requests");
const requestDuration = meter.createHistogram("catalog_http_duration", {
  unit: "s", advice: { explicitBucketBoundaries: [0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2, 5] },
});
const messages = meter.createCounter("catalog_worker_messages");
const messageDuration = meter.createHistogram("catalog_worker_duration", { unit: "s" });
const messageAge = meter.createHistogram("catalog_worker_message_age", {
  unit: "s", advice: { explicitBucketBoundaries: [0.1, 0.5, 1, 2, 5, 15, 30, 60, 120, 300] },
});
const cacheReads = meter.createCounter("catalog_cache_reads");
const secondsSince = (started) => (performance.now() - started) / 1000;
const methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"];

export function logEvent(level, message, fields = {}, span = trace.getActiveSpan()) {
  const ids = span?.spanContext();
  const record = { level, message, ...fields };
  if (ids && trace.isSpanContextValid(ids)) {
    Object.assign(record, { trace_id: ids.traceId, span_id: ids.spanId });
  }
  console[level === "error" ? "error" : "log"](JSON.stringify(record));
}

export function observeRequest(request, response, path) {
  if (["/healthz", "/readyz", "/health"].includes(path)) return;
  const started = performance.now();
  const span = trace.getActiveSpan();
  let route = ["/", "/cache/clear", "/products/cheapest"].includes(path) ? path : "unknown";
  if (/^\/products\/[A-Za-z0-9-]+\/reviews$/.test(path)) route = "/products/{sku}/reviews";
  if (/^\/products\/[A-Za-z0-9-]+\/reviews\/[a-f0-9]{64}$/.test(path)) route = "/products/{sku}/reviews/{id}";
  const method = methods.includes(request.method) ? request.method : "OTHER";
  span?.setAttribute("http.route", route);
  span?.updateName(`${method} ${route}`);
  response.once("finish", () => {
    const status_class = `${Math.trunc(response.statusCode / 100)}xx`;
    const duration = secondsSince(started);
    requests.add(1, { route, method, status_class });
    requestDuration.record(duration, { route, method, status_class });
    logEvent(status_class === "5xx" ? "error" : "info", "HTTP request completed", {
      route, method, status: response.statusCode, duration_s: duration,
    }, span);
  });
}

export function recordMessageAge(queue, createdAt, receivedAt) {
  messageAge.record(Math.max(0, receivedAt - Date.parse(createdAt)) / 1000, { queue });
}

export function recordCacheRead(result) {
  cacheReads.add(1, { result });
}

export function observeGalera(pool) {
  if (!process.env.OTEL_EXPORTER_OTLP_ENDPOINT) return;
  const members = meter.createObservableGauge("catalog_galera_members");
  const expected = meter.createObservableGauge("catalog_galera_members_expected");
  const ready = meter.createObservableGauge("catalog_galera_ready");
  meter.addBatchObservableCallback(async (result) => {
    result.observe(expected, Number(process.env.GALERA_EXPECTED_MEMBERS || 1));
    try {
      const [rows] = await pool.query({
        sql: "SHOW GLOBAL STATUS WHERE Variable_name IN ('wsrep_cluster_size', 'wsrep_ready')",
        timeout: 2000,
      });
      const status = new Map(rows.map(({ Variable_name, Value }) => [Variable_name.toLowerCase(), Value]));
      result.observe(members, Number(status.get("wsrep_cluster_size") ?? 0));
      result.observe(ready, status.get("wsrep_ready") === "ON" ? 1 : 0);
    } catch {
      result.observe(ready, 0);
    }
  }, [members, expected, ready]);
}

const headerGetter = {
  keys: (headers) => Object.keys(headers),
  get: (headers, key) => Buffer.isBuffer(headers[key]) ? headers[key].toString("utf8") : headers[key],
};

function markError(span, error) {
  span.setStatus({ code: SpanStatusCode.ERROR });
  span.setAttribute("error.type", error instanceof Error ? error.name : "Error");
}

export async function publishWithTrace(destination, type, headers, operation) {
  return tracer.startActiveSpan("rabbitmq publish", {
    kind: SpanKind.PRODUCER,
    attributes: { "messaging.system": "rabbitmq", "messaging.destination.name": destination, "messaging.operation.name": "publish", "catalog.event.type": type },
  }, async (span) => {
    try {
      const carrier = { ...headers };
      propagation.inject(context.active(), carrier);
      return await operation(carrier);
    } catch (error) {
      markError(span, error);
      throw error;
    } finally {
      span.end();
    }
  });
}

export async function consumeWithTrace(queue, headers, operation) {
  const parent = propagation.extract(context.active(), headers ?? {}, headerGetter);
  return tracer.startActiveSpan("rabbitmq process", {
    kind: SpanKind.CONSUMER,
    attributes: { "messaging.system": "rabbitmq", "messaging.destination.name": queue, "messaging.operation.name": "process" },
  }, parent, async (span) => {
    const started = performance.now();
    let outcome = "failed";
    try {
      outcome = await operation();
      if (outcome !== "ack") span.setStatus({ code: SpanStatusCode.ERROR });
      return outcome;
    } catch (error) {
      markError(span, error);
      throw error;
    } finally {
      messages.add(1, { queue, outcome });
      messageDuration.record(secondsSince(started), { queue, outcome });
      logEvent(outcome === "ack" ? "info" : "error", "RabbitMQ delivery handled", { queue, outcome }, span);
      span.end();
    }
  });
}

export const shutdownTelemetry = async () => globalThis[Symbol.for("parcial3.otel.shutdown")]?.();
