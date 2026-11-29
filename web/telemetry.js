import { context, propagation, SpanKind, SpanStatusCode, trace } from "@opentelemetry/api";
import { BatchSpanProcessor, WebTracerProvider } from "@opentelemetry/sdk-trace-web";
import { OTLPTraceExporter } from "@opentelemetry/exporter-trace-otlp-http";
import { resourceFromAttributes } from "@opentelemetry/resources";

const provider = new WebTracerProvider({
  resource: resourceFromAttributes({ "service.name": "catalog-browser" }),
  spanProcessors: [new BatchSpanProcessor(new OTLPTraceExporter({
    url: new URL("/otlp/v1/traces", location.origin).href,
  }), { maxQueueSize: 64, maxExportBatchSize: 16 })],
});
provider.register();
const tracer = provider.getTracer("catalog-web");
const setter = { set: (headers, key, value) => headers.set(key, value) };

globalThis.catalogFetch = async (path, options = {}) => {
  const url = new URL(path, location.origin);
  if (url.origin !== location.origin || !url.pathname.startsWith("/api/")) return fetch(path, options);
  const route = url.pathname.replace(/\/products\/[^/]+\/reviews(?:\/[a-f0-9]{64})?$/, "/products/{sku}/reviews");
  const method = options.method ?? "GET";
  const span = tracer.startSpan(`${method} ${route}`, { kind: SpanKind.CLIENT, attributes: {
    "http.request.method": method, "http.route": route,
  } });
  try {
    const headers = new Headers(options.headers);
    propagation.inject(trace.setSpan(context.active(), span), headers, setter);
    const response = await fetch(path, { ...options, headers });
    span.setAttribute("http.response.status_code", response.status);
    if (!response.ok) span.setStatus({ code: SpanStatusCode.ERROR });
    return response;
  } catch (error) {
    span.setStatus({ code: SpanStatusCode.ERROR });
    throw error;
  } finally {
    span.end();
  }
};
