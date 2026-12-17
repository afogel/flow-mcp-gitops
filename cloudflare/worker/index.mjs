const REQUEST_HEADERS = [
  "accept",
  "authorization",
  "content-type",
  "last-event-id",
  "mcp-protocol-version",
  "mcp-session-id",
];

export default {
  async fetch(request, env, ctx) {
    const { hostname, pathname, search } = new URL(request.url);
    if (hostname !== env.PUBLIC_HOST || pathname !== "/mcp" || search) {
      return new Response("Not found", { status: 404 });
    }
    if (!["GET", "POST", "DELETE"].includes(request.method)) {
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, POST, DELETE" } });
    }
    if (request.headers.has("Origin")) return new Response("Forbidden", { status: 403 });

    const audience = ctx.access?.aud;
    if (!audience || audience !== env.ACCESS_AUDIENCE) {
      const stage = audience ? "access-audience" : "access-context-missing";
      return new Response("Forbidden", { status: 403, headers: { "X-Flow-MCP-Denial": stage } });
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
