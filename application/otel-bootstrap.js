import { randomUUID } from "node:crypto";
import { register } from "node:module";
import { NodeSDK } from "@opentelemetry/sdk-node";
import { getNodeAutoInstrumentations } from "@opentelemetry/auto-instrumentations-node";

if (process.env.OTEL_EXPORTER_OTLP_ENDPOINT && process.env.OTEL_SDK_DISABLED !== "true") {
  register("@opentelemetry/instrumentation/hook.mjs", import.meta.url);
  process.env.OTEL_LOGS_EXPORTER ??= "none";
  process.env.OTEL_TRACES_EXPORTER ??= "otlp";
  process.env.OTEL_METRICS_EXPORTER ??= "otlp";
  process.env.OTEL_EXPORTER_OTLP_PROTOCOL ??= "http/protobuf";
  process.env.OTEL_METRIC_EXPORT_INTERVAL ??= "15000";
  process.env.OTEL_PROPAGATORS ??= "tracecontext";
  process.env.OTEL_RESOURCE_ATTRIBUTES = [
    process.env.OTEL_RESOURCE_ATTRIBUTES,
    `service.instance.id=${process.env.HOSTNAME || randomUUID()}`,
  ].filter(Boolean).join(",");
  process.env.OTEL_NODE_ENABLED_INSTRUMENTATIONS = "http,mysql2,mongodb,redis,redis-4";
  const sdk = new NodeSDK({
    instrumentations: getNodeAutoInstrumentations({
      "@opentelemetry/instrumentation-http": {
        ignoreIncomingRequestHook: ({ url }) => /^\/(healthz|readyz)(?:\?|$)/.test(url ?? ""),
      },
      "@opentelemetry/instrumentation-mongodb": { enhancedDatabaseReporting: false },
    }),
  });
  sdk.start();
  globalThis[Symbol.for("parcial3.otel.shutdown")] = () => sdk.shutdown();
}
