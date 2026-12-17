import test from "node:test";
import assert from "node:assert/strict";
import worker from "./index.mjs";

const audience = "flow-access-audience";
const publicHost = "flow-mcp.example.com";

test("gateway requires the verified Access audience and origin bearer, and preserves streaming", async () => {
  const calls = [];
  const env = {
    ACCESS_AUDIENCE: audience,
    PUBLIC_HOST: publicHost,
    FLOW_ORIGIN: {
      async fetch(url, options) {
        calls.push({ url, options });
        return options.headers.get("authorization") === "Bearer test-bearer"
          ? new Response("data: test\n\n", { headers: { "Content-Type": "text/event-stream" } })
          : new Response("Forbidden", { status: 403 });
      },
    },
  };
  const request = (path = "/mcp", headers = {}, host = publicHost) =>
    new Request("https://" + host + path, { method: "POST", headers, body: "{}" });

  const authorized = { access: { aud: audience } };
  const bearer = { authorization: "Bearer test-bearer" };
  const assertion = { "Cf-Access-Jwt-Assertion": "untrusted-request-header" };
  const missing = await worker.fetch(request("/mcp", { ...bearer, ...assertion }), env, {});
  assert.equal(missing.status, 403);
  assert.equal(missing.headers.get("X-Flow-MCP-Denial"), "access-context-missing");
  const mismatch = await worker.fetch(request("/mcp", bearer), env, { access: { aud: "wrong" } });
  assert.equal(mismatch.status, 403);
  assert.equal(mismatch.headers.get("X-Flow-MCP-Denial"), "access-audience");
  assert.equal((await worker.fetch(request("/mcp", { Origin: "https://browser.example" }), env, authorized)).status, 403);
  assert.equal((await worker.fetch(request("/"), env, authorized)).status, 404);
  assert.equal((await worker.fetch(request("/mcp", {}, "preview.example"), env, authorized)).status, 404);
  assert.equal(calls.length, 0);

  const accessOnly = await worker.fetch(request(), env, authorized);
  assert.equal(accessOnly.status, 403);
  assert.equal(accessOnly.headers.get("X-Flow-MCP-Denial"), "origin");
  const response = await worker.fetch(request("/mcp", {
    ...assertion,
    "CF-Access-Client-Id": "never forwarded",
    "CF-Access-Client-Secret": "never forwarded",
    Authorization: "Bearer test-bearer",
    "Mcp-Session-Id": "test-session",
  }), env, authorized);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Content-Type"), "text/event-stream");
  assert.equal(response.headers.get("Cache-Control"), "no-store");
  assert.equal(await response.text(), "data: test\n\n");
  assert.equal(calls.length, 2);
  assert.equal(calls[1].url, "http://127.0.0.1:8765/mcp");
  const { headers } = calls[1].options;
  assert.equal(headers.get("Mcp-Session-Id"), "test-session");
  assert.equal(headers.get("Cf-Access-Jwt-Assertion"), null);
  assert.equal(headers.get("CF-Access-Client-Id"), null);
  assert.equal(headers.get("CF-Access-Client-Secret"), null);
});
