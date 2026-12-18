// Entity names as Kong's utf8_name accepts them: ASCII alphanumerics, ".", "-", "_", "~"
// and any non-ASCII code point (C1 controls included, surrogates excluded: Kong rejects
// invalid UTF-8 and encodeURIComponent throws on them). Hosts stay ASCII.
const safeSegment = /^(?!\.{1,2}$)[A-Za-z0-9_.~\u0080-\uD7FF\uE000-\u{10FFFF}-]{1,255}$/u;
const hostSegment = /^(?!\.{1,2}$)[A-Za-z0-9_.~-]{1,255}$/;
const healthStates = new Set(["HEALTHY", "UNHEALTHY", "DNS_ERROR", "HEALTHCHECKS_OFF"]);
const pageLimit = 3;
const responseLimit = 1024 * 1024;

export class DiagnosticError extends Error {}

function origin(value, allowHttp) {
  const url = URL.parse(value ?? "");
  if (!url || url.username || url.password || url.pathname !== "/" || url.search || url.hash
      || (url.protocol !== "https:" && !(allowHttp && url.protocol === "http:"))) {
    throw new DiagnosticError("invalid_origin");
  }
  return url.origin;
}

export function loadSettings(env) {
  const allowHttp = env.KYORUX_MCP_ALLOW_HTTP === "1";
  const token = env.KYORUX_MCP_ADMIN_TOKEN;
  if (!token || !/^[\x21-\x7e]+$/.test(token)) throw new DiagnosticError("admin_token_required");
  const admin = origin(env.KYORUX_MCP_ADMIN_ORIGIN, allowHttp);
  const prometheus = env.KYORUX_MCP_PROMETHEUS_ORIGIN && origin(env.KYORUX_MCP_PROMETHEUS_ORIGIN, allowHttp);
  const job = env.KYORUX_MCP_PROMETHEUS_JOB;
  const workspace = env.KYORUX_MCP_PROMETHEUS_WORKSPACE;
  if (prometheus && (!job?.trim() || job.length > 255 || workspace === undefined || workspace.length > 255)) {
    throw new DiagnosticError("prometheus_job_and_workspace_required");
  }
  return { admin, token, prometheus, job, workspace };
}

async function readJson(base, path, params, signal, token) {
  const url = new URL(path, base);
  if (url.origin !== base) throw new DiagnosticError("invalid_request_origin");
  url.search = params ? new URLSearchParams(params) : "";
  const headers = { accept: "application/json", ...(token ? { authorization: "Bearer " + token } : {}) };
  const response = await fetch(url, { headers, redirect: "error", signal });
  if (!response.ok) {
    await response.body?.cancel();
    if (response.status === 404) return null;
    if (response.status === 401 || response.status === 403) throw new DiagnosticError("source_access_denied");
    throw new DiagnosticError("source_unavailable");
  }
  if (!response.body) throw new DiagnosticError("invalid_source_response");
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let size = 0;
  let body = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > responseLimit) throw new DiagnosticError("response_limit_exceeded");
      body += decoder.decode(value, { stream: true });
    }
    return JSON.parse(body + decoder.decode());
  } finally {
    await reader.cancel().catch(() => {});
  }
}

function segment(value) {
  if (typeof value !== "string" || !safeSegment.test(value)) throw new DiagnosticError("invalid_entity_identifier");
  return encodeURIComponent(value);
}

// Output and metric labels are bounded in code points, like the lookup schema.
function label(value, limit = 255) {
  return typeof value === "string" && [...value].length <= limit ? value : null;
}

function timeoutMs(value) {
  return Number.isSafeInteger(value) && value > 0 ? value : null;
}

async function collection(get, path) {
  let offset;
  const rows = [];
  for (let page = 0; page < pageLimit; page += 1) {
    const result = await get(path, { size: "100", ...(offset ? { offset } : {}) });
    if (!result || !Array.isArray(result.data)) throw new DiagnosticError("invalid_collection");
    rows.push(...result.data.slice(0, 100));
    if (!result.next && !result.offset) return { rows, truncated: result.data.length > 100 };
    offset = result.offset;
    if (result.data.length > 100 || typeof offset !== "string" || offset.length === 0 || offset.length > 2048) break;
  }
  return { rows, truncated: true };
}

async function routeAndService(get, route) {
  const entity = await get("/routes/" + segment(route));
  if (!entity) throw new DiagnosticError("route_not_found");
  const service = entity.service?.id ? await get("/services/" + segment(entity.service.id)) : null;
  if (entity.service?.id && !service) throw new DiagnosticError("service_not_found");
  return { entity, service };
}

function plugins(result, scope, routeId) {
  return result.rows.filter(plugin => plugin && label(plugin.name)
    && (scope !== "global" || (!plugin.service && !plugin.route && !plugin.consumer && !plugin.consumer_group))
    // /services/{id}/plugins also lists plugins bound to the service and another route.
    && (scope !== "service" || !plugin.route?.id || plugin.route.id === routeId))
    .map(plugin => ({ id: plugin.id, name: plugin.name, scope, enabled: plugin.enabled === true }));
}

// The most specific scope wins when the same plugin appears in several listings.
function uniquePlugins(lists) {
  const seen = new Set();
  const out = [];
  for (const plugin of lists.flat()) {
    const key = typeof plugin.id === "string" ? plugin.id : null;
    if (key && seen.has(key)) continue;
    if (key) seen.add(key);
    out.push({ name: plugin.name, scope: plugin.scope, enabled: plugin.enabled });
  }
  return out;
}

async function upstreamHealth(get, service) {
  if (!service) return { status: "route_has_no_service" };
  if (typeof service.host !== "string" || !hostSegment.test(service.host)) return { status: "direct_or_unsupported_host" };
  const path = "/upstreams/" + segment(service.host);
  const upstream = await get(path);
  if (!upstream) return { status: "no_configured_upstream" };
  try {
    const result = await collection(get, path + "/health");
    const counts = {};
    for (const target of result.rows) {
      const state = healthStates.has(target?.health) ? target.health : "UNKNOWN";
      counts[state] = (counts[state] ?? 0) + 1;
    }
    return { status: "observed", checked_at: new Date().toISOString(), counts, truncated: result.truncated };
  } catch (error) {
    if (error instanceof DiagnosticError && error.message === "source_access_denied") throw error;
    return { status: "health_unavailable" };
  }
}

export async function inspectRoute(settings, route) {
  const signal = AbortSignal.timeout(8000);
  const get = (path, params) => readJson(settings.admin, path, params, signal, settings.token);
  const { entity, service } = await routeAndService(get, route);
  const [routePlugins, servicePlugins, globalPlugins, health] = await Promise.all([
    collection(get, "/routes/" + segment(entity.id) + "/plugins"),
    service ? collection(get, "/services/" + segment(service.id) + "/plugins") : { rows: [], truncated: false },
    collection(get, "/plugins"),
    upstreamHealth(get, service),
  ]);
  return {
    route: { id: entity.id, name: label(entity.name), protocols: (entity.protocols ?? []).filter(p => label(p) !== null).slice(0, 10) },
    service: service ? { id: service.id, name: label(service.name), protocol: label(service.protocol),
      connect_timeout_ms: timeoutMs(service.connect_timeout), read_timeout_ms: timeoutMs(service.read_timeout),
      write_timeout_ms: timeoutMs(service.write_timeout) } : null,
    plugin_inventory: uniquePlugins([plugins(routePlugins, "route", entity.id),
      plugins(servicePlugins, "service", entity.id), plugins(globalPlugins, "global", entity.id)]),
    plugin_inventory_truncated: [routePlugins, servicePlugins, globalPlugins].some(result => result.truncated),
    upstream_health: health,
  };
}

function metricRows(result) {
  if (result?.status !== "success" || result.data?.resultType !== "vector" || !Array.isArray(result.data.result)
      || result.warnings?.length) throw new DiagnosticError("metrics_unavailable");
  return result.data.result.map(row => {
    const code = row.metric?.code;
    const rawValue = row.value?.[1];
    const value = Number(rawValue);
    if (typeof code !== "string" || !/^[1-5][0-9]{2}$/.test(code) || typeof rawValue !== "string"
        || !rawValue || !Number.isFinite(value) || value < 0) {
      throw new DiagnosticError("metrics_unavailable");
    }
    const source = { kong: "gateway", service: "upstream" }[row.metric?.source];
    return { code, source: typeof source === "string" ? source : "unknown", value };
  });
}

// The exporter creates a series on its first increment, and increase() has no zero
// baseline, so a first burst (1, 1, 1) counts as 0. Samples alone cannot tell such a
// series from an existing counter returning after a scrape gap, or place increments
// before or inside the window. So the counts stay increase() only, aggregated in
// Prometheus, and a series with no sample in the hour before the window makes the result
// partial, reporting its last value as an upper bound of the errors it may add.
export function routeErrorQueries(filters, minutes) {
  const matcher = Object.entries(filters).map(([key, value]) => key + "=" + JSON.stringify(value)).join(",");
  const series = "kong_http_requests_total{" + matcher + "}";
  const selector = series + "[" + minutes + "m]";
  return {
    increases: "sum by (code,source) (increase(" + selector + "))",
    insufficient: "count by (code,source) (count_over_time(" + selector + ") < 2)",
    created: "sum by (code,source) (last_over_time(" + selector + ") unless last_over_time("
      + series + "[1h] offset " + minutes + "m))",
  };
}


export async function summarizeRouteErrors(settings, route, minutes) {
  if (!Number.isInteger(minutes) || minutes < 1 || minutes > 60) throw new DiagnosticError("invalid_window");
  const signal = AbortSignal.timeout(8000);
  const get = (path, params) => readJson(settings.admin, path, params, signal, settings.token);
  const { entity, service } = await routeAndService(get, route);
  if (!settings.prometheus) return { status: "metrics_unavailable", reason: "metrics_source_not_configured" };
  // The exporter labels series with the full name (or the ID / host without one), so a
  // long name must not silently select another series.
  const routeLabel = typeof entity.name === "string" ? label(entity.name, 1024) : label(entity.id);
  const serviceLabel = !service ? "" : typeof service.name === "string" ? label(service.name, 1024) : label(service.host);
  if (!routeLabel || serviceLabel === null) return { status: "metrics_unavailable", reason: "route_labels_unavailable" };

  const filters = { job: settings.job, workspace: settings.workspace, route: routeLabel, service: serviceLabel };
  const queries = routeErrorQueries(filters, minutes);
  const time = new Date().toISOString();
  let counts, sparse, created;
  try {
    const query = expression => readJson(settings.prometheus, "/api/v1/query", { query: expression, time }, signal);
    const [increases, insufficient, newSeries] = await Promise.all([
      query(queries.increases), query(queries.insufficient), query(queries.created),
    ]);
    counts = metricRows(increases);
    sparse = metricRows(insufficient).filter(row => row.value > 0);
    created = metricRows(newSeries).filter(row => row.value > 0);
  } catch {
    return { status: "metrics_unavailable", reason: "unable_to_query_metrics" };
  }
  if (!counts.length) {
    return { status: "metrics_unavailable", reason: sparse.length ? "insufficient_samples" : "no_route_series" };
  }
  const requests = counts.reduce((total, row) => total + row.value, 0);
  const groups = new Map();
  for (const { code, source, value } of counts) {
    if (code[0] !== "5" || value === 0) continue;
    const key = code + ":" + source;
    groups.set(key, { code: Number(code), source, estimated_count: (groups.get(key)?.estimated_count ?? 0) + value });
  }
  const breakdown = [...groups.values()].sort((a, b) => b.estimated_count - a.estimated_count);
  const errors = breakdown.reduce((total, row) => total + row.estimated_count, 0);
  const partial = sparse.length > 0 || created.length > 0;
  const newSeries = created.map(({ code, source, value }) => ({ code: Number(code), source, at_most: value }))
    .sort((a, b) => b.at_most - a.at_most);
  return {
    status: partial ? "partial" : requests > 0 ? "observed" : "no_observed_requests",
    window_minutes: minutes, evaluated_at: time, estimated_requests: requests,
    estimated_5xx: (partial && errors === 0) || requests === 0 ? null : errors,
    estimated_5xx_ratio: requests > 0 && !partial ? errors / requests : null,
    breakdown,
    ...(newSeries.length ? { new_series: newSeries } : {}),
    ...(sparse.length ? { reason: "some_series_have_insufficient_samples" }
      : newSeries.length ? { reason: "series_created_in_window" } : {}),
  };
}
