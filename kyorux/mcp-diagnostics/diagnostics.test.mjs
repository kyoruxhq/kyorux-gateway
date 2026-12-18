import assert from "node:assert/strict";
import { createServer } from "node:http";
import { once } from "node:events";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const token = "synthetic-read-only-token";
const protectedValue = "synthetic-value-that-cannot-leave-the-source";

async function fixture(handler) {
  const server = createServer(handler);
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  return { url: "http://127.0.0.1:" + server.address().port, close: () => new Promise(resolve => server.close(resolve)) };
}

function reply(res, data, status = 200) {
  res.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify(data));
}

// Picks the fixture vector for each of the three route error queries.
function metricResult(query, { increases = [], sparse = [], created = [] }) {
  if (query.startsWith("count by (code,source) (count_over_time(")) return sparse;
  if (query.startsWith("sum by (code,source) (last_over_time(")) return created;
  if (query.startsWith("sum by (code,source) (increase(")) return increases;
  throw new Error("unexpected query " + query);
}

async function connect(adminURL, metrics) {
  const client = new Client({ name: "diagnostic-tests", version: "1.0.0" });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [fileURLToPath(new URL("server.mjs", import.meta.url))],
    env: {
      KYORUX_MCP_ALLOW_HTTP: "1", KYORUX_MCP_ADMIN_ORIGIN: adminURL, KYORUX_MCP_ADMIN_TOKEN: token,
      ...(metrics ? { KYORUX_MCP_PROMETHEUS_ORIGIN: metrics, KYORUX_MCP_PROMETHEUS_JOB: "k-test",
        KYORUX_MCP_PROMETHEUS_WORKSPACE: "default" } : {}),
    },
    stderr: "pipe",
  });
  let stderr = "";
  transport.stderr?.on("data", chunk => { stderr += chunk; });
  await client.connect(transport);
  client.stderrText = () => stderr;
  return client;
}

test("a real MCP client receives bounded route context and a 5xx source breakdown over stdio", async () => {
  const adminRequests = [];
  const metricRequests = [];
  let sparse = false;
  const admin = await fixture((req, res) => {
    const url = new URL(req.url, "http://localhost");
    adminRequests.push({ method: req.method, path: url.pathname, offset: url.searchParams.get("offset"), authorization: req.headers.authorization });
    const rows = {
      "/routes/demo": { id: "route-uuid", name: "demo", service: { id: "service-uuid" }, protocols: ["http"] },
      "/services/service-uuid": { id: "service-uuid", host: "example-upstream", name: "demo-service", read_timeout: 1000 },
      "/routes/route-uuid/plugins": { data: [{ name: "rate-limiting", enabled: true, config: { password: protectedValue } }] },
      "/services/service-uuid/plugins": { data: [] },
      "/plugins": url.searchParams.has("offset") ? { data: [{ name: "prometheus", enabled: true }] }
        : { data: [{ name: "key-auth", consumer: { id: "excluded" } }], next: "https://unexpected.invalid/", offset: "next-page" },
      "/upstreams/example-upstream": { id: "upstream-id" },
      "/upstreams/example-upstream/health": { data: [{ health: "HEALTHY", target: protectedValue }, { health: "UNHEALTHY" }] },
    };
    return Object.hasOwn(rows, url.pathname) ? reply(res, rows[url.pathname]) : reply(res, {}, 404);
  });
  const metrics = await fixture((req, res) => {
    const url = new URL(req.url, "http://localhost");
    const query = url.searchParams.get("query");
    metricRequests.push({ method: req.method, path: url.pathname, query, at: url.searchParams.get("time"),
      authorization: req.headers.authorization });
    const row = (code, source, count) => ({ metric: { code, source, instance: "i" }, value: [0, count] });
    const result = metricResult(query, {
      sparse: sparse ? [row("504", "kong", "1")] : [],
      increases: [row("200", "service", "88"), row("503", "service", "10"), row("502", "kong", "2")],
    });
    reply(res, { status: "success", data: { resultType: "vector", result } });
  });
  const client = await connect(admin.url, metrics.url);
  try {
    const listing = await client.listTools();
    assert.deepEqual(listing.tools.map(tool => tool.name), ["inspect_route", "summarize_route_errors", "get_runbook"]);
    assert.ok(listing.tools.every(tool => tool.annotations.readOnlyHint));
    const inspection = await client.callTool({ name: "inspect_route", arguments: { route: "demo" } });
    assert.deepEqual(inspection.structuredContent.upstream_health.counts, { HEALTHY: 1, UNHEALTHY: 1 });
    assert.deepEqual(inspection.structuredContent.plugin_inventory.map(plugin => plugin.name), ["rate-limiting", "prometheus"]);
    assert.ok(!JSON.stringify(inspection).includes(protectedValue));
    assert.ok(!JSON.stringify(inspection).includes("example-upstream"));
    assert.ok(adminRequests.some(request => request.path === "/plugins" && request.offset === "next-page"));

    const summary = await client.callTool({ name: "summarize_route_errors", arguments: { route: "demo", minutes: 5 } });
    assert.equal(summary.structuredContent.estimated_requests, 100);
    assert.equal(summary.structuredContent.estimated_5xx_ratio, 0.12);
    assert.deepEqual(summary.structuredContent.breakdown, [
      { code: 503, source: "upstream", estimated_count: 10 },
      { code: 502, source: "gateway", estimated_count: 2 },
    ]);
    assert.equal(metricRequests.length, 3);
    assert.ok(metricRequests.every(request => request.at === metricRequests[0].at));
    assert.ok(metricRequests.every(request => request.path === "/api/v1/query" && request.method === "GET"
      && request.authorization === undefined
      && request.query.includes('job="k-test",workspace="default",route="demo",service="demo-service"')));

    sparse = true;
    const partial = await client.callTool({ name: "summarize_route_errors", arguments: { route: "demo" } });
    assert.equal(partial.structuredContent.status, "partial");
    assert.equal(partial.structuredContent.estimated_5xx_ratio, null);
    const before = adminRequests.length;
    const denied = await client.callTool({ name: "inspect_route", arguments: { route: "../config" } });
    assert.equal(denied.isError, true);
    assert.equal(adminRequests.length, before);
    assert.ok(adminRequests.every(request => request.method === "GET" && request.authorization === "Bearer " + token));
    assert.ok(!client.stderrText().includes(token), "the Admin API token must never reach the logs");
  } finally {
    await client.close();
    await Promise.all([admin.close(), metrics.close()]);
  }
});

test("missing metrics and an unknown route produce distinct results without raw error bodies", async () => {
  const admin = await fixture((req, res) => req.url === "/routes/r"
    ? reply(res, { id: "r" }) : reply(res, { secret: protectedValue }, 404));
  const client = await connect(admin.url);
  try {
    const missing = await client.callTool({ name: "summarize_route_errors", arguments: { route: "r" } });
    assert.deepEqual(missing.structuredContent, { status: "metrics_unavailable", reason: "metrics_source_not_configured" });
    const unknown = await client.callTool({ name: "inspect_route", arguments: { route: "missing" } });
    assert.equal(unknown.isError, true);
    assert.equal(unknown.content[0].text, '{"reason":"route_not_found"}');
  } finally {
    await client.close();
    await admin.close();
  }
});

test("platform references cover the evaluation catalog without making live requests", async () => {
  const { readFile } = await import("node:fs/promises");
  const cases = JSON.parse(await readFile(new URL("evals/cases.json", import.meta.url), "utf8"));
  let requests = 0;
  const admin = await fixture((_req, res) => {
    requests += 1;
    reply(res, { secret: protectedValue }, 500);
  });
  const client = await connect(admin.url);
  try {
    const { tools } = await client.listTools();
    const { resources } = await client.listResources();
    const topics = new Set(cases.map(item => item.runbook));
    assert.equal(new Set(cases.map(item => item.id)).size, cases.length);
    assert.deepEqual(new Set(resources.map(item => item.uri)), new Set([...topics].map(topic => "kyorux://runbooks/" + topic)));
    for (const item of cases) {
      assert.ok(item.question && item.expected.length && item.must_not_claim.length);
      assert.ok(item.live_tools.every(name => tools.some(tool => tool.name === name)));
    }
    for (const topic of topics) {
      const uri = "kyorux://runbooks/" + topic;
      const read = await client.readResource({ uri });
      assert.equal(read.contents[0].mimeType, "text/markdown");
      const result = await client.callTool({ name: "get_runbook", arguments: { topic } });
      assert.deepEqual(result.structuredContent, { kind: "reference", uri, text: read.contents[0].text });
      assert.ok(!JSON.stringify(result).includes(protectedValue));
    }
    await assert.rejects(client.readResource({ uri: "file:///etc/passwd" }));
    const disallowed = await client.callTool({ name: "get_runbook", arguments: { topic: "../.env" } });
    assert.equal(disallowed.isError, true);
    assert.equal(requests, 0);
  } finally {
    await client.close();
    await admin.close();
  }
});

test("route metrics distinguish observed zero errors from missing, idle and sparse evidence", async () => {
  const admin = await fixture((_req, res) => reply(res, { id: "r" }));
  const row = (code, value) => ({ metric: { code, source: "service", instance: "i" }, value: [0, value] });
  let increases = [], sparse = [];
  const metrics = await fixture((req, res) => {
    const query = new URL(req.url, "http://localhost").searchParams.get("query");
    reply(res, { status: "success", data: { resultType: "vector", result: metricResult(query, { increases, sparse }) } });
  });
  const client = await connect(admin.url, metrics.url);
  try {
    const summary = async () => (await client.callTool({ name: "summarize_route_errors", arguments: { route: "r" } })).structuredContent;
    assert.deepEqual(await summary(), { status: "metrics_unavailable", reason: "no_route_series" });
    increases = [row("200", "0")];
    assert.equal((await summary()).status, "no_observed_requests");
    assert.equal((await summary()).estimated_5xx, null);
    increases = [row("200", "50")];
    assert.equal((await summary()).status, "observed");
    assert.equal((await summary()).estimated_5xx, 0);
    sparse = [row("503", "1")];
    const partial = await summary();
    assert.equal(partial.status, "partial");
    assert.equal(partial.estimated_5xx, null);
    assert.equal(partial.estimated_5xx_ratio, null);
  } finally {
    await client.close();
    await Promise.all([admin.close(), metrics.close()]);
  }
});

test("a 5xx series created inside the window makes the result partial with an upper bound", async () => {
  const admin = await fixture((_req, res) => reply(res, { id: "r", name: "r" }));
  const queries = [];
  const row = (code, value) => ({ metric: { code, source: "service" }, value: [0, value] });
  let vectors = {};
  const metrics = await fixture((req, res) => {
    const query = new URL(req.url, "http://localhost").searchParams.get("query");
    queries.push(query);
    reply(res, { status: "success", data: { resultType: "vector", result: metricResult(query, vectors) } });
  });
  const client = await connect(admin.url, metrics.url);
  const summary = async () => (await client.callTool({ name: "summarize_route_errors",
    arguments: { route: "r", minutes: 5 } })).structuredContent;
  try {
    // A first burst scraped at 1, 1, 1: increase() is 0, but the result must not read as
    // "observed, zero errors".
    vectors = { increases: [row("200", "50"), row("503", "0")], created: [row("503", "1")] };
    let result = await summary();
    assert.equal(result.status, "partial");
    assert.equal(result.reason, "series_created_in_window");
    assert.equal(result.estimated_5xx, null);
    assert.equal(result.estimated_5xx_ratio, null);
    assert.deepEqual(result.new_series, [{ code: 503, source: "upstream", at_most: 1 }]);
    assert.ok(queries.some(query => /^sum by \(code,source\) \(last_over_time\(kong_http_requests_total\{[^}]*\}\[5m\]\) unless last_over_time\(kong_http_requests_total\{[^}]*\}\[1h\] offset 5m\)\)$/.test(query)));

    // An existing counter returning after a scrape gap looks the same: its whole history is
    // only an upper bound, never added to the estimate.
    vectors = { increases: [row("200", "50"), row("503", "2")], created: [row("503", "1000")] };
    result = await summary();
    assert.equal(result.status, "partial");
    assert.equal(result.estimated_5xx, 2);
    assert.deepEqual(result.breakdown, [{ code: 503, source: "upstream", estimated_count: 2 }]);
    assert.deepEqual(result.new_series, [{ code: 503, source: "upstream", at_most: 1000 }]);

    // No new series: the usual observed result, without new_series.
    vectors = { increases: [row("200", "50"), row("503", "2")] };
    result = await summary();
    assert.equal(result.status, "observed");
    assert.equal(result.new_series, undefined);
  } finally {
    await client.close();
    await Promise.all([admin.close(), metrics.close()]);
  }
});

test("the plugin inventory lists each plugin once and only when it applies to the inspected route", async () => {
  const admin = await fixture((req, res) => {
    const rows = {
      "/routes/route-a": { id: "ra", name: "route-a", service: { id: "s" } },
      "/services/s": { id: "s", host: "10.0.0.1", name: "svc" },
      "/routes/ra/plugins": { data: [
        { id: "p-route", name: "acl", route: { id: "ra" } },
        { id: "p-both", name: "cors", service: { id: "s" }, route: { id: "ra" } },
      ] },
      "/services/s/plugins": { data: [
        { id: "p-svc", name: "key-auth", service: { id: "s" } },
        { id: "p-other", name: "rate-limiting", service: { id: "s" }, route: { id: "rb" } },
        { id: "p-both", name: "cors", service: { id: "s" }, route: { id: "ra" } },
      ] },
      "/plugins": { data: [{ id: "p-global", name: "prometheus" }, { id: "p-other", name: "rate-limiting", service: { id: "s" }, route: { id: "rb" } }] },
    };
    const path = new URL(req.url, "http://localhost").pathname;
    return Object.hasOwn(rows, path) ? reply(res, rows[path]) : reply(res, {}, 404);
  });
  const client = await connect(admin.url);
  try {
    const result = await client.callTool({ name: "inspect_route", arguments: { route: "route-a" } });
    assert.deepEqual(result.structuredContent.plugin_inventory.map(plugin => plugin.name + ":" + plugin.scope),
      ["acl:route", "cors:route", "key-auth:service", "prometheus:global"]);
  } finally {
    await client.close();
    await admin.close();
  }
});

test("UTF-8 route names that Kong accepts are looked up, encoded", async () => {
  const paths = [];
  const admin = await fixture((req, res) => {
    paths.push(req.url.split("?")[0]);
    if (req.url.startsWith("/routes/caf%C3%A9")) return reply(res, { id: "rc", name: "café" });
    return reply(res, { data: [] });
  });
  const client = await connect(admin.url);
  try {
    const result = await client.callTool({ name: "inspect_route", arguments: { route: "café" } });
    assert.equal(result.isError, undefined);
    assert.equal(result.structuredContent.route.name, "café");
    assert.ok(paths.includes("/routes/caf%C3%A9"));
    // C1 characters are valid in Kong names; lone surrogates are not, and never reach the API.
    await client.callTool({ name: "inspect_route", arguments: { route: "a\u0085b" } });
    assert.ok(paths.includes("/routes/a%C2%85b"));
    const before = paths.length;
    const surrogate = await client.callTool({ name: "inspect_route", arguments: { route: "a\uD800b" } });
    assert.equal(JSON.parse(surrogate.content[0].text).reason, "invalid_entity_identifier");
    assert.equal(paths.length, before);
  } finally {
    await client.close();
    await admin.close();
  }
});

test("limits and source failures give fixed reasons", async () => {
  let mode = "denied";
  let followed = 0;
  const elsewhere = await fixture((_req, res) => { followed += 1; reply(res, { id: "r", name: "r" }); });
  const pluginPages = [];
  const admin = await fixture((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (mode === "denied") return reply(res, { message: protectedValue }, 401);
    if (mode === "forbidden") return reply(res, { message: protectedValue }, 403);
    if (mode === "redirect") return res.writeHead(302, { location: elsewhere.url + url.pathname }).end();
    if (url.pathname === "/plugins") pluginPages.push(url.searchParams.get("offset"));
    if (mode === "huge" && url.pathname === "/routes/r") {
      return res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ id: "r", pad: "x".repeat(1100 * 1024) }));
    }
    if (url.pathname === "/routes/r") return reply(res, { id: "r", name: "r" });
    // Endless pagination: the inventory stops after three pages and says so.
    const page = Number(url.searchParams.get("offset") ?? 0);
    return reply(res, { data: [{ id: "p" + url.pathname + page, name: "plugin-" + page }], offset: String(page + 1) });
  });
  let metricsMode = "down";
  const metrics = await fixture((_req, res) => metricsMode === "down"
    ? reply(res, { status: "error" }, 503)
    : reply(res, { status: "success", warnings: ["partial data"], data: { resultType: "vector", result: [] } }));
  const client = await connect(admin.url, metrics.url);
  const reason = result => JSON.parse(result.content[0].text).reason;
  try {
    assert.equal(reason(await client.callTool({ name: "inspect_route", arguments: { route: "r" } })), "source_access_denied");
    mode = "forbidden";
    assert.equal(reason(await client.callTool({ name: "inspect_route", arguments: { route: "r" } })), "source_access_denied");
    mode = "redirect";
    assert.equal(reason(await client.callTool({ name: "inspect_route", arguments: { route: "r" } })), "source_unavailable");
    assert.equal(followed, 0, "redirects are never followed");
    mode = "huge";
    assert.equal(reason(await client.callTool({ name: "inspect_route", arguments: { route: "r" } })), "response_limit_exceeded");
    mode = "paged";
    const paged = await client.callTool({ name: "inspect_route", arguments: { route: "r" } });
    assert.equal(paged.structuredContent.plugin_inventory_truncated, true);
    assert.deepEqual(pluginPages, [null, "1", "2"], "at most three pages per collection");
    const summary = async () => (await client.callTool({ name: "summarize_route_errors", arguments: { route: "r" } })).structuredContent;
    assert.deepEqual(await summary(), { status: "metrics_unavailable", reason: "unable_to_query_metrics" });
    metricsMode = "warnings";
    assert.deepEqual(await summary(), { status: "metrics_unavailable", reason: "unable_to_query_metrics" });
    const extra = await client.callTool({ name: "inspect_route", arguments: { route: "r", verbose: true } });
    assert.equal(extra.isError, true);
    assert.ok(!client.stderrText().includes(token) && !client.stderrText().includes(protectedValue));
  } finally {
    await client.close();
    await Promise.all([admin.close(), metrics.close(), elsewhere.close()]);
  }
});

test("an unreadable runbook gives a fixed reason, never the installation path", async () => {
  const { readRunbook } = await import("./runbooks.mjs");
  const missing = new URL("missing-runbooks-dir/", import.meta.url);
  await assert.rejects(readRunbook("routing", missing), error => error.message === "runbook_unavailable");
});
