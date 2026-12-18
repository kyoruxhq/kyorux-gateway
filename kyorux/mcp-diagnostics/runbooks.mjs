import { readFile } from "node:fs/promises";
import { DiagnosticError } from "./diagnostics.mjs";

export const runbooks = {
  "traffic-5xx": "Attribute HTTP errors using route metrics and current gateway evidence",
  routing: "Inspect a route, plugin attachments and target health",
  "admin-api": "Interpret Admin API access and deployment failures",
  "kyui-access": "Interpret console sign-in, authorization and session audit",
};

export function runbookUri(topic) {
  return "kyorux://runbooks/" + topic;
}

// Errors carry a fixed reason: the SDK copies error.message to the client, and a raw
// readFile error would disclose the installation path.
export async function readRunbook(topic, base = new URL("runbooks/", import.meta.url)) {
  if (!Object.hasOwn(runbooks, topic)) throw new DiagnosticError("unknown_runbook");
  try {
    return await readFile(new URL(topic + ".md", base), "utf8");
  } catch {
    throw new DiagnosticError("runbook_unavailable");
  }
}
