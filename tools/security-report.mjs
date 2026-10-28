// PRINT THE SECURITY FINDINGS TO THE JOB LOG.
//
// The analyzers already write machine-readable reports, and those reports are uploaded as artifacts. An artifact is
// not enough during review: a red run has to say which detector fired and where, without downloading a file or
// rerunning the analyzer locally. This script prints that list. It does not decide the gate - Slither does that
// through the action's `fail-on`, and Aderyn through the exit code below.
//
// Usage:
//   node tools/security-report.mjs aderyn aderyn-report.json
//   node tools/security-report.mjs slither slither.sarif
import { existsSync, readFileSync } from "node:fs";

const [format, file] = process.argv.slice(2);

if (!format || !file) {
  console.error("usage: node tools/security-report.mjs <aderyn|slither> <report>");
  process.exit(2);
}
if (!existsSync(file)) {
  console.error(`${format}: report not found at ${file}`);
  process.exit(2);
}

const report = JSON.parse(readFileSync(file, "utf8"));

function printAderyn() {
  const high = Array.isArray(report?.high_issues?.issues) ? report.high_issues.issues : [];
  const low = Array.isArray(report?.low_issues?.issues) ? report.low_issues.issues : [];
  const highCount = Number(report?.issue_count?.high ?? high.length);
  const lowCount = Number(report?.issue_count?.low ?? low.length);

  console.log(`Aderyn: ${highCount} high, ${lowCount} low`);
  for (const issue of high) {
    console.log(`[high] ${issue.detector_name}: ${issue.title}`);
    for (const instance of issue.instances || []) {
      console.log(`       ${instance.contract_path}:${instance.line_no}`);
    }
  }
  for (const issue of low) {
    console.log(`[low]  ${issue.detector_name}: ${issue.title}`);
    for (const instance of issue.instances || []) {
      console.log(`       ${instance.contract_path}:${instance.line_no}`);
    }
  }

  // ADERYN 0.6 HAS TWO LEVELS: high and low. Low is the floor and stays visible; a high issue is the only thing above
  // it, so it is the gate.
  if (highCount > 0) process.exitCode = 1;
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

if (format === "aderyn") printAderyn();
else if (format === "slither") printSlither();
else {
  console.error(`unknown report format: ${format}`);
  process.exit(2);
}
