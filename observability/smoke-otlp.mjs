import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer, get } from "node:http";
import { consumeWithTrace, observeRequest, publishWithTrace, shutdownTelemetry } from "../application/telemetry.js";

const server = createServer((request, response) => {
  observeRequest(request, response, "/products/cheapest");
  publishWithTrace("catalog.events", "catalog.refresh", {}, async (headers) => {
    assert.match(headers.traceparent, /^00-[a-f0-9]{32}-[a-f0-9]{16}-01$/);
    await consumeWithTrace("catalog.events", headers, async () => "ack");
  }).then(() => response.end("ok"), (error) => response.writeHead(500).end(error.message));
});
try {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const status = await new Promise((resolve, reject) => {
    get(`http://127.0.0.1:${server.address().port}/products/cheapest`, (response) => {
      response.resume();
      response.on("end", () => resolve(response.statusCode));
    }).on("error", reject);
  });
  assert.equal(status, 200);
} finally {
  await new Promise((resolve) => server.close(resolve));
  await shutdownTelemetry();
}
