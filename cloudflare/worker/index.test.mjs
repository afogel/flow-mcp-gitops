import test from "node:test";
import assert from "node:assert/strict";
import { generateKeyPairSync, sign } from "node:crypto";
import worker from "./index.mjs";

const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const issuer = "https://flow-test.cloudflareaccess.com";
const audience = "flow-access-audience";
const publicHost = "flow-mcp.example.com";
const jwk = { ...publicKey.export({ format: "jwk" }), kid: "test-key" };
const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");

function jwt(override = {}) {
  const signed = [
    encode({ alg: "RS256", kid: "test-key" }),
    encode({ iss: issuer, aud: [audience], exp: Date.now() / 1000 + 60, ...override }),
  ].join(".");
  return signed + "." + sign("RSA-SHA256", Buffer.from(signed), privateKey).toString("base64url");
}

test("gateway requires Access, forwards the bearer unchanged, and preserves streaming", async (t) => {
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.equal(url.href, issuer + "/cdn-cgi/access/certs");
    return Response.json({ keys: [jwk] });
  });
  const calls = [];
  const env = {
    ACCESS_ISSUER: issuer,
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

  assert.equal((await worker.fetch(request(), env)).status, 403);
  assert.equal((await worker.fetch(request("/mcp", { authorization: "Bearer test-bearer" }), env)).status, 403);
  assert.equal((await worker.fetch(request("/mcp", { "Cf-Access-Jwt-Assertion": jwt({ aud: ["wrong"] }) }), env)).status, 403);
  assert.equal((await worker.fetch(request("/mcp", { "Cf-Access-Jwt-Assertion": jwt({ exp: 1 }) }), env)).status, 403);
  assert.equal((await worker.fetch(request("/mcp", { "Cf-Access-Jwt-Assertion": jwt().split(".").slice(0, 2).join(".") + ".AAAA" }), env)).status, 403);
  assert.equal((await worker.fetch(request("/mcp", { Origin: "https://browser.example" }), env)).status, 403);
  assert.equal((await worker.fetch(request("/"), env)).status, 404);
  assert.equal((await worker.fetch(request("/mcp", {}, "preview.example"), env)).status, 404);
  assert.equal(calls.length, 0);

  assert.equal((await worker.fetch(request("/mcp", { "Cf-Access-Jwt-Assertion": jwt() }), env)).status, 403);
  const response = await worker.fetch(request("/mcp", {
    "Cf-Access-Jwt-Assertion": jwt(),
    "CF-Access-Client-Id": "never forwarded",
    "CF-Access-Client-Secret": "never forwarded",
    Authorization: "Bearer test-bearer",
    "Mcp-Session-Id": "test-session",
  }), env);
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
