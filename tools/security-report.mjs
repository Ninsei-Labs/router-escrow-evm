// PRINT THE SECURITY FINDINGS TO THE JOB LOG.
//
// The analyzers already write machine-readable reports, and those reports are uploaded as artifacts. An artifact is
// not enough during review: a red run has to say which detector fired and where, without downloading a file or
// rerunning the analyzer locally. This script prints that list. It does not replace the analyzer's own parser:
// Slither decides through the action's `fail-on`, Semgrep and Solhint through the exit code below.
//
// Usage:
//   node tools/security-report.mjs semgrep semgrep-report.json
//   node tools/security-report.mjs solhint solhint-report.json
//   node tools/security-report.mjs slither slither.sarif
import { existsSync, readFileSync } from "node:fs";

const [format, file] = process.argv.slice(2);

if (!format || !file) {
  console.error("usage: node tools/security-report.mjs <semgrep|solhint|slither> <report>");
  process.exit(2);
}
if (!existsSync(file)) {
  console.error(`${format}: report not found at ${file}`);
  process.exit(2);
}

const report = JSON.parse(readFileSync(file, "utf8"));

function printSemgrep() {
  const results = Array.isArray(report?.results) ? report.results : [];
  const errors = Array.isArray(report?.errors) ? report.errors : [];
  const counts = { high: 0, medium: 0, low: 0 };

  for (const result of results) {
    const raw = String(result?.extra?.severity || "INFO").toUpperCase();
    const severity = raw === "ERROR" ? "high" : raw === "WARNING" ? "medium" : "low";
    counts[severity] += 1;
    const message = String(result?.extra?.message || "").replace(/\s+/g, " ").trim();
    console.log(`[${severity}] ${result?.check_id || "unknown"}: ${message}`);
    console.log(`       ${result?.path || "(unknown file)"}:${result?.start?.line ?? "?"}`);
  }

  console.log(`Semgrep: ${counts.high} high, ${counts.medium} medium, ${counts.low} low`);
  if (results.length === 0 && errors.length === 0) console.log("Semgrep: no findings");
  for (const error of errors) {
    console.log(`[error] Semgrep could not read the tree: ${String(error?.message || error).slice(0, 300)}`);
  }
  // A parser failure is not a clean report; neither is an ERROR-severity finding.
  if (errors.length > 0 || counts.high > 0) process.exitCode = 1;
}

function printSolhint() {
  const messages = Array.isArray(report) ? report.filter((m) => m && m.ruleId) : [];
  const errors = messages.filter((m) => String(m.severity || "").toLowerCase() === "error");
  const warnings = messages.filter((m) => String(m.severity || "").toLowerCase() === "warning");

  console.log(`Solhint: ${errors.length} errors, ${warnings.length} warnings`);
  for (const message of [...errors, ...warnings]) {
    const level = String(message.severity || "").toLowerCase();
    console.log(`[${level}] ${message.ruleId}: ${message.message}`);
    console.log(`       ${message.filePath || "(unknown file)"}:${message.line ?? "?"}:${message.column ?? "?"}`);
  }
  if (messages.length === 0) console.log("Solhint: no findings");
  if (errors.length > 0) process.exitCode = 1;
}

function severityOf(result, rule) {
  // SLITHER PUTS ITS SEVERITY IN `security-severity`, NOT IN `level`: every result is SARIF `warning`, while the rule
  // carries 4.0 for a medium finding and 0.0 for an informational one. Use the rule score when it is present, and
  // fall back to the SARIF level for analyzers that do use it.
  const score = Number(rule?.properties?.["security-severity"]);
  if (Number.isFinite(score)) {
    if (score >= 7) return "high";
    if (score >= 4) return "medium";
    if (score > 0) return "low";
    return "informational";
  }
  const level = String(result.level || "warning").toLowerCase();
  if (level === "error") return "high";
  if (level === "warning") return "medium";
  if (level === "note") return "low";
  return "informational";
}

function printSlither() {
  const runs = Array.isArray(report?.runs) ? report.runs : [];
  const counts = { high: 0, medium: 0, low: 0, informational: 0 };
  let printed = 0;

  for (const run of runs) {
    const rules = new Map();
    for (const rule of run?.tool?.driver?.rules || []) rules.set(rule.id, rule);
    for (const result of run?.results || []) {
      const rule = rules.get(result.ruleId);
      const severity = severityOf(result, rule);
      counts[severity] += 1;
      const location = result.locations?.[0]?.physicalLocation || {};
      const uri = location.artifactLocation?.uri || "(unknown file)";
      const line = location.region?.startLine ?? "?";
      const message = String(result.message?.text || result.message?.markdown || "").replace(/\s+/g, " ").trim();
      console.log(`[${severity}] ${rule?.name || result.ruleId || "unknown"}: ${message}`);
      console.log(`       ${uri}:${line}`);
      printed += 1;
    }
  }

  console.log(
    `Slither: ${counts.high} high, ${counts.medium} medium, ${counts.low} low, ${counts.informational} informational`
  );
  if (printed === 0) console.log("Slither: no findings");
}

if (format === "semgrep") printSemgrep();
else if (format === "solhint") printSolhint();
else if (format === "slither") printSlither();
else {
  console.error(`unknown report format: ${format}`);
  process.exit(2);
}
