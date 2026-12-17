const REQUEST_HEADERS = [
  "accept",
  "authorization",
  "content-type",
  "last-event-id",
  "mcp-protocol-version",
  "mcp-session-id",
];

function bytes(base64url) {
  return Uint8Array.from(atob(base64url.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
}

function decodeJson(base64url) {
  return JSON.parse(new TextDecoder().decode(bytes(base64url)));
}

async function verifyAccess(jwt, issuer, audience) {
  if (!jwt || !issuer || !audience || jwt.length > 8192) return false;
  const parts = jwt.split(".");
  if (parts.length !== 3) return false;
  const [header, claims, signature] = parts;
  const { alg, kid } = decodeJson(header);
  if (alg !== "RS256" || typeof kid !== "string") return false;

  const { aud, exp, iss, nbf } = decodeJson(claims);
  const now = Date.now() / 1000;
  if (iss !== issuer || !Array.isArray(aud) || !aud.includes(audience)) return false;
  if (!Number.isFinite(exp) || exp <= now) return false;
  if (nbf !== undefined && (!Number.isFinite(nbf) || nbf > now)) return false;

  const response = await fetch(new URL("/cdn-cgi/access/certs", issuer), {
    redirect: "error",
    cf: { cacheTtl: 300, cacheEverything: true },
  });
  if (!response.ok) return false;
  const { keys } = await response.json();
  const jwk = keys.find((key) => key.kid === kid && key.kty === "RSA");
  if (!jwk) return false;
  const algorithm = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };
  const key = await crypto.subtle.importKey("jwk", jwk, algorithm, false, ["verify"]);
  return crypto.subtle.verify(algorithm, key, bytes(signature), new TextEncoder().encode(header + "." + claims));
}

export default {
  async fetch(request, env) {
    const { hostname, pathname, search } = new URL(request.url);
    if (hostname !== env.PUBLIC_HOST || pathname !== "/mcp" || search) {
      return new Response("Not found", { status: 404 });
    }
    if (!["GET", "POST", "DELETE"].includes(request.method)) {
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, POST, DELETE" } });
    }
    if (request.headers.has("Origin")) return new Response("Forbidden", { status: 403 });

    const access = request.headers.get("Cf-Access-Jwt-Assertion");
    if (!await verifyAccess(access, env.ACCESS_ISSUER, env.ACCESS_AUDIENCE).catch(() => false)) {
      return new Response("Forbidden", { status: 403, headers: { "X-Flow-MCP-Denial": "worker-jwt" } });
    }

    const headers = new Headers();
    for (const name of REQUEST_HEADERS) {
      const value = request.headers.get(name);
      if (value !== null) headers.set(name, value);
    }
    const upstream = await env.FLOW_ORIGIN.fetch("http://127.0.0.1:8765/mcp", {
      method: request.method,
      headers,
      body: request.method === "POST" ? request.body : undefined,
      redirect: "manual",
    }).catch(() => null);
    if (!upstream || (upstream.status >= 300 && upstream.status < 400)) {
      return new Response("MCP upstream unavailable", { status: 502 });
    }
    const responseHeaders = new Headers(upstream.headers);
    responseHeaders.set("Cache-Control", "no-store");
    responseHeaders.delete("X-Flow-MCP-Denial");
    if (upstream.status === 401 || upstream.status === 403) {
      responseHeaders.set("X-Flow-MCP-Denial", "origin");
    }
    return new Response(upstream.body, { status: upstream.status, headers: responseHeaders });
  },
};
