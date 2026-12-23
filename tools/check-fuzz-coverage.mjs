// Check that a fuzz campaign actually executed each named action in a harness.
//
// Fuzzer reports list a test as "passed" even when the action body was never reached. This tool reads the
// lcov line counts and requires at least one executed line inside every named function body. It is used by the
// manual deep-fuzz workflow after the multi-order Medusa run.
//
// Usage:
//   node tools/check-fuzz-coverage.mjs <lcov> <source> <action> [<action> ...]
//   node tools/check-fuzz-coverage.mjs --self-test

import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";

function selfTest() {
  const dir = mkdtempSync(join(tmpdir(), "fuzz-coverage-self-test-"));
  const source = [
    "contract Harness {",
    "    function oneLine(uint256 time) external {",
    "        _helper(time);",
    "    }",
    "    function sameLine(uint256 time) external { _helper(time); }",
    "    function _helper(uint256 time) private {",
    "        count = time;",
    "    }",
    "}",
  ].join("\n");
  const lcovOf = (rows) => ["SF:/tmp/Harness.sol", ...rows.map(([line, count]) => `DA:${line},${count}`),
    "end_of_record"].join("\n");
  const cases = [
    { name: "one-line body with an executed line passes", rows: [[3, 1]], actions: ["oneLine"], fail: false },
    { name: "single-line function with an executed declaration line passes", rows: [[5, 1]], actions: ["sameLine"], fail: false },
    { name: "an action with no executed line fails and is named", rows: [[5, 1], [7, 1]], actions: ["oneLine"],
      fail: true, mentions: "oneLine" },
    { name: "a helper line does not make an uncovered action pass", rows: [[5, 1], [7, 1]],
      actions: ["oneLine", "sameLine"], fail: true, mentions: "oneLine" },
    { name: "a missing function fails and is named", rows: [[3, 1]], actions: ["missingAction"],
      fail: true, mentions: "missingAction" },
  ];
  const problems = [];
  try {
    const file = join(dir, "Harness.sol");
    writeFileSync(file, source);
    for (const [index, item] of cases.entries()) {
      const lcov = join(dir, `case-${index}.lcov`);
      writeFileSync(lcov, lcovOf(item.rows));
      const result = spawnSync(process.execPath, [fileURLToPath(import.meta.url), lcov, file, ...item.actions], {
        encoding: "utf8",
      });
      const output = String(result.stdout || "") + String(result.stderr || "");
      const failed = result.status !== 0;
      if (failed !== item.fail || (item.mentions && !output.includes(item.mentions))) {
        problems.push(item.name + ": exit " + result.status + " output " + output.trim());
      } else {
        console.log("  ok    self-test: " + item.name);
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  if (problems.length) {
    for (const problem of problems) console.error("  FAIL  self-test: " + problem);
    console.error("FAILED: " + problems.length + " self-test case(s)");
    process.exit(1);
  }
  console.log("self-test: " + cases.length + " cases passed");
  process.exit(0);
}

if (process.argv.includes("--self-test")) selfTest();

const [lcovPath, sourcePath, ...actions] = process.argv.slice(2);
if (!lcovPath || !sourcePath || actions.length === 0) {
  throw new Error("usage: check-fuzz-coverage.mjs <lcov> <source> <action> [...]");
}

const source = readFileSync(sourcePath, "utf8").split(/\r?\n/);
const ranges = new Map();
for (const action of actions) {
  // The action name comes from the caller, never from the fuzz report. Escape it before building the matcher so a
  // name containing regex metacharacters cannot turn into a pattern.
  const escaped = action.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const pattern = new RegExp(`function\\s+${escaped}\\s*\\(`);
  const start = source.findIndex((line) => pattern.test(line));
  if (start === -1) throw new Error(`no function ${action} in ${sourcePath}`);
  // Start the brace scan at the declaration line. A one-line body such as
  // `function claimAction(...) external { _claim(...); }` must not move the range into the next function.
  const bodyStart = start;
  let depth = 0;
  let end = bodyStart;
  for (let i = bodyStart; i < source.length; i++) {
    for (const char of source[i]) {
      if (char === "{") depth++;
      if (char === "}") depth--;
    }
    if (depth === 0) {
      end = i;
      break;
    }
  }
  // Include the line after the declaration, but keep a single-line body on its declaration line.
  ranges.set(action, { start: bodyStart === end ? bodyStart + 1 : bodyStart + 2, end: end + 1 }); // 1-based
}

const counts = new Map();
let current = null;
for (const line of readFileSync(lcovPath, "utf8").split(/\r?\n/)) {
  if (line.startsWith("SF:")) {
    current = basename(line.slice(3).trim()) === basename(sourcePath) ? new Map() : null;
    if (current) counts.set("file", current);
  } else if (current && line.startsWith("DA:")) {
    const [number, count] = line.slice(3).split(",");
    current.set(Number(number), Number(count));
  }
}
const fileCounts = counts.get("file");
if (!fileCounts) throw new Error(`${lcovPath} has no section for ${sourcePath}`);

let failed = 0;
for (const [action, range] of ranges) {
  let executed = 0;
  for (let line = range.start; line <= range.end; line++) {
    if ((fileCounts.get(line) || 0) > 0) executed++;
  }
  if (executed === 0) {
    console.error(`FAIL ${action}: no executed line in ${range.start}-${range.end}`);
    failed++;
  } else {
    console.log(`ok   ${action}: ${executed} executed line(s)`);
  }
}
if (failed > 0) process.exit(1);
