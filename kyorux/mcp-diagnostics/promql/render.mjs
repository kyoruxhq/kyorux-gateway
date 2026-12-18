// Renders a promtool unit test that evaluates the exact route error queries against
// timestamped samples: `node promql/render.mjs > test.yml && promtool test rules test.yml`.
// The node tests use prepared query results; this checks the PromQL itself.
import { routeErrorQueries } from "../diagnostics.mjs";

const filters = { job: "k-test", workspace: "default", route: "r", service: "s" };
const queries = routeErrorQueries(filters, 5);
// An empty label (consumer="") is no label in Prometheus, so it is left out here.
const labels = (code, instance) =>
  `{job="k-test",workspace="default",route="r",service="s",code="${code}",source="service",instance="${instance}"}`;
const series = (code, instance) => "kong_http_requests_total" + labels(code, instance);

// One-minute scrapes, evaluated at minute 70 with a five-minute window (minutes 65 to 70).
// - a: 200 grows by 10 per minute; a 503 series appears at minute 66 (first burst
//   1, 1, 1, 1) and a 504 series at minute 66 with 1, 5, 9, 9.
// - b: an existing 503 counter at 1000 that was not scraped from minute 2 to 65 (gap).
// - c: an established 503 counter growing by 2 per minute.
// promtool: "_xN" is N missing samples, "vxN" is N + 1 samples.
const test = {
  rule_files: [],
  evaluation_interval: "1m",
  tests: [{
    interval: "1m",
    input_series: [
      { series: series("200", "a"), values: "0+10x70" },
      { series: series("503", "a"), values: "_x66 1 1 1 1" },
      { series: series("504", "a"), values: "_x66 1 5 9 9" },
      { series: series("503", "b"), values: "1000 1000 _x64 1000x4" },
      { series: series("503", "c"), values: "0+2x70" },
    ],
    promql_expr_test: [
      {
        // New in the window, or back after a gap longer than the lookback: an upper bound.
        expr: queries.created,
        eval_time: "70m",
        exp_samples: [
          { labels: '{code="503",source="service"}', value: 1001 },
          { labels: '{code="504",source="service"}', value: 9 },
        ],
      },
      {
        expr: queries.insufficient,
        eval_time: "70m",
        exp_samples: [],
      },
      {
        // increase() misses the first burst (0) and the gap (0), counts c (10) and
        // extrapolates the 1, 5, 9, 9 series to 35/3.
        expr: queries.increases,
        eval_time: "70m",
        exp_samples: [
          { labels: '{code="200",source="service"}', value: 50 },
          { labels: '{code="503",source="service"}', value: 10 },
          { labels: '{code="504",source="service"}', value: 35 / 3 },
        ],
      },
    ],
  }],
};

process.stdout.write(JSON.stringify(test, null, 2) + "\n");
