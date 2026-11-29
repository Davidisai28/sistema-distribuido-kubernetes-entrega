import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import test from "node:test";
import { context, propagation, SpanKind, trace } from "@opentelemetry/api";
import { AsyncLocalStorageContextManager } from "@opentelemetry/context-async-hooks";
import { W3CTraceContextPropagator } from "@opentelemetry/core";
import { InMemorySpanExporter, TracerProvider, SimpleSpanProcessor } from "@opentelemetry/sdk-trace";
import { confirmedPublisher } from "../broker.js";
import { consumeWithTrace, observeRequest } from "../telemetry.js";

test("HTTP context survives RabbitMQ confirmation, delivery and confirmed retry", async () => {
  const exporter = new InMemorySpanExporter();
  const provider = new TracerProvider({ spanProcessors: [new SimpleSpanProcessor({ exporter })] });
  trace.setGlobalTracerProvider(provider);
  context.setGlobalContextManager(new AsyncLocalStorageContextManager().enable());
  propagation.setGlobalPropagator(new W3CTraceContextPropagator());
  const channel = new EventEmitter();
  const published = [];
  channel.publish = (_target, _key, _content, options, confirm) => {
    published.push(options.headers);
    confirm();
  };
  const publish = confirmedPublisher(channel);
  try {
    const incoming = provider.getTracer("test");
    await incoming.startActiveSpan("HTTP POST", { kind: SpanKind.SERVER }, async (http) => {
      await publish("parcial3.events", "reviews.created", Buffer.from("{}"));
      assert.match(published[0].traceparent, /^00-[a-f0-9]{32}-[a-f0-9]{16}-01$/);
      http.end();
    });
    await consumeWithTrace("reviews.created", { traceparent: Buffer.from(published[0].traceparent) }, async () => {
      await publish("", "reviews.created.retry.1", Buffer.from("{}"), { headers: { "retry-attempt": 1 } });
      return "retry";
    });
    await consumeWithTrace("reviews.created", published[1], async () => "ack");
    const [producer, http, retry, consumer, finalConsumer] = exporter.getFinishedSpans();
    assert.equal(published[1]["retry-attempt"], 1);
    assert.equal(producer.parentSpanContext.spanId, http.spanContext().spanId);
    assert.equal(consumer.parentSpanContext.spanId, producer.spanContext().spanId);
    assert.equal(retry.parentSpanContext.spanId, consumer.spanContext().spanId);
    assert.equal(finalConsumer.parentSpanContext.spanId, retry.spanContext().spanId);
    assert.ok(exporter.getFinishedSpans().every((span) => span.spanContext().traceId === http.spanContext().traceId));
  } finally {
    await provider.shutdown();
    propagation.disable();
    context.disable();
    trace.disable();
  }
});

test("API RED telemetry omits probes and removes identifiers from route names", (t) => {
  const log = t.mock.method(console, "log", () => {});
  const response = new EventEmitter();
  observeRequest({ method: "GET" }, response, "/readyz");
  assert.equal(response.listenerCount("finish"), 0);
  observeRequest({ method: "GET" }, response, "/products/ST-001/reviews");
  assert.equal(response.listenerCount("finish"), 1);
  response.statusCode = 200;
  response.emit("finish");
  assert.equal(JSON.parse(log.mock.calls[0].arguments[0]).route, "/products/{sku}/reviews");
});
